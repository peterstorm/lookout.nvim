-- CT-5 acceptance: the review panel and the inline file pane against goldens (AS-024, AS-025, FR-031,
-- FR-032, FR-033; AD-19). Everything runs through the production path (AD-15): the real `setup`,
-- `:Review` through Neovim's command dispatcher, keys through Neovim's input with mappings applied, the
-- real event loop; observed on the panel and pane buffers, lookout's extmarks and folds.
--
-- Panel format these goldens fix (types/review.lua, lookout.PanelLine): line 1 `#<n> <title>`; line 2
-- the byline `<author> → <base> · <checks> · <checkout>`; a collapsed section is its header alone,
-- prefixed "▸ ", an expanded one its header without the prefix, then its entries indented two spaces.
-- A file line is `  <mark> <change> <path>`, then `  💬<threads>` when the file has threads, then
-- `  +<added> −<removed>` (each part only when non-zero; − is U+2212); mark ✓ viewed, • changed since
-- viewed, a space unviewed. Generated files (repository-marked or lockfiles) collapse into one line
-- `  ▸ <k> generated (<first path> …) collapsed`; the header count `Files  <viewed>/<total> viewed`
-- counts every file, generated ones included.

local world = require("support.world")
local rw = require("acceptance.support.review_world")

local WAIT = world.WAIT_MS
local HEAD = rw.lines("head", "src/auth.lua")

---The real setup (lua/lookout/init.lua): real ports and wiring.
local function setup(w, extra)
  require("lookout").setup(w:setup_opts(extra))
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Keys through Neovim's input queue, mappings applied ("mx": remap, execute now).
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---Runs the event loop until pred() holds, or fails naming `what`.
local function wait_for(what, pred, ms)
  if not vim.wait(ms or WAIT, pred, 10) then
    error("timed out waiting for " .. what, 2)
  end
end

---Runs the event loop until get() equals `expected`, then asserts it (the failure shows both).
local function wait_eq(what, expected, get, ms)
  vim.wait(ms or WAIT, function()
    return vim.deep_equal(expected, get())
  end, 10)
  eq(expected, get(), what)
end

---A fresh world: `before(w)` adjusts the model, then the stand-in gh is served, Neovim enters the
---repository and lookout is set up.
---@param opts { before: fun(w: review_world.World)?, checkout: table?, threads: boolean?, serve: table?, setup: table? }?
---@return review_world.World
local function start(opts)
  opts = opts or {}
  local w = rw.new()
  if opts.checkout then
    w:checkout(opts.checkout)
  end
  if opts.threads then
    w:with_threads()
  end
  if opts.before then
    opts.before(w)
  end
  w:serve(opts.serve)
  w:enter()
  setup(w, opts.setup)
  return w
end

---`:Review <args>`, then waits for #142's panel with its Files section.
local function open_review(...)
  review(...)
  wait_for("the review panel of #142", function()
    if rw.panel() == nil then
      return false -- polled from right after `:Review`, before the tab exists
    end
    local lines = rw.panel_lines()
    return lines[1] == "#142 Refactor auth" and rw.section(lines, "Files") ~= nil
  end)
end

---<CR> on a file's panel line; waits until the pane shows it (with `lines`, when given).
---@return integer win
---@return integer buf
local function open_file(path, lines)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil
      and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
      and (lines == nil or vim.deep_equal(lines, rw.buf_lines(buf)))
  end)
  local win, buf = rw.pane()
  return assert(win), assert(buf)
end

---Saves a draft in the composer the last key opened, as typed: replace its text, :w, close the float.
local function compose(text)
  wait_for("the composer float", rw.in_float)
  press("<Esc>ggcG" .. text .. "<Esc>")
  vim.api.nvim_cmd({ cmd = "write" }, {})
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

---The lines from a section header to the line before the next unindented line.
local function section_block(lines, name)
  local first = rw.section(lines, name)
  if first == nil then
    return {}
  end
  local block = { lines[first] }
  for i = first + 1, #lines do
    if not vim.startswith(lines[i], "  ") then
      break
    end
    block[#block + 1] = lines[i]
  end
  return block
end

local FILES_GOLDEN = {
  "Files  0/7 viewed",
  "    M src/auth.lua  +4 −2",
  "    D src/old.lua  −10",
  "    A src/token.lua  +12",
  "    M src/user.lua  +1 −1",
  "    M src/util.lua  +1 −1",
  "  ▸ 2 generated (gen/schema.lua …) collapsed",
}

local THREAD_OPEN = { "src/auth.lua:40", "alice", "should this be httpOnly?" }
local THREAD_RESOLVED = { "src/auth.lua:52", "bob", "use a constant here" }

---The panel with each thread entry that names its location, author and first body line replaced by a
---tag (the entry's exact layout is CT-6's): `<thread src/auth.lua:40>`.
local function masked_panel()
  local out = {}
  for i, line in ipairs(rw.panel_lines()) do
    out[i] = line
    for _, t in ipairs({ THREAD_OPEN, THREAD_RESOLVED }) do
      local all = vim.startswith(line, "  ")
      for _, part in ipairs(t) do
        all = all and line:find(part, 1, true) ~= nil
      end
      if all then
        out[i] = "<thread " .. t[1] .. ">"
      end
    end
  end
  return out
end

local GOLDEN = {
  "#142 Refactor auth",
  "alice → main · ✓ checks · snapshot",
  "▸ Description",
  "Files  0/7 viewed",
  "    M src/auth.lua  💬2  +4 −2",
  "    D src/old.lua  −10",
  "    A src/token.lua  +12",
  "    M src/user.lua  +1 −1",
  "    M src/util.lua  +1 −1",
  "  ▸ 2 generated (gen/schema.lua …) collapsed",
  "Threads  1 open · 1 resolved",
  "<thread src/auth.lua:40>",
  "<thread src/auth.lua:52>",
  "Pending  0 drafts",
  "Outdated  0",
  "▸ Commits (2)",
}

describe("review panel", function()
  it("AS-024: the panel shows the header, description, files with counts and threads, generated files, threads, drafts and commits", function()
    start({ threads = true })
    open_review("142")
    wait_eq("the panel", GOLDEN, masked_panel)
  end)

  it("AS-024: the description is collapsed by default and <CR> expands and collapses it", function()
    start()
    open_review("142")
    rw.focus_panel("^▸ Description$")
    press("<CR>")
    wait_eq("the expanded description", { "Description", "  Moves session handling into auth.", "  Adds a token module." }, function()
      local lines = rw.panel_lines()
      return vim.list_slice(lines, 3, 5)
    end)
    rw.focus_panel("^Description$")
    press("<CR>")
    wait_eq("the collapsed description", "▸ Description", function()
      return rw.panel_lines()[3]
    end)
    truthy(rw.find(rw.panel_lines(), "Moves session handling", 1) == nil, "the body is hidden again")
  end)

  it("AS-024: the commit list is collapsed by default and <CR> lists every commit, oldest first", function()
    local w = start()
    open_review("142")
    local commits = w:pr().commits
    wait_eq("the commits header", "▸ Commits (2)", function()
      local lines = rw.panel_lines()
      return lines[#lines]
    end)
    rw.focus_panel("^▸ Commits")
    press("<CR>")
    wait_eq("the expanded commit list", {
      "Commits (2)",
      "  " .. rw.short(commits[1]) .. " Harden session cookie",
      "  " .. rw.short(commits[2]) .. " Add token module",
    }, function()
      return section_block(rw.panel_lines(), "Commits")
    end)
    rw.focus_panel("^Commits")
    press("<CR>")
    wait_eq("the collapsed commit list", { "▸ Commits (2)" }, function()
      return section_block(rw.panel_lines(), "Commits")
    end)
  end)

  it("AS-024: pending drafts and outdated drafts are listed in their sections", function()
    local w = start()
    open_review("142")
    local pane = open_file("src/auth.lua", HEAD)
    rw.focus(pane, 40)
    press("c")
    compose("nit: rename")
    rw.focus(rw.pane(), 32)
    press("c")
    compose("check secure")
    wait_for("two pending drafts", function()
      local block = section_block(rw.panel_lines(), "Pending")
      return block[1] == "Pending  2 drafts" and #block == 3
    end)

    local pushed = rw.lines("head", "src/auth.lua")
    pushed[32] = 'local secure = os.getenv("SECURE") == "1"'
    w:push({ ["src/auth.lua"] = pushed }, "Read secure from the environment")
    w:serve()
    rw.focus_panel("^#142")
    press("R")
    wait_for("the rewritten line's draft to become outdated", function()
      local lines = rw.panel_lines()
      local pending, outdated = section_block(lines, "Pending"), section_block(lines, "Outdated")
      return pending[1] == "Pending  1 draft"
        and #pending == 2
        and pending[2]:find("src/auth.lua:40", 1, true) ~= nil
        and pending[2]:find("nit: rename", 1, true) ~= nil
        and outdated[1] == "Outdated  1"
        and #outdated >= 2
        and table.concat(outdated, "\n"):find("check secure", 1, true) ~= nil
    end)
  end)

  it("AS-024: every panel line has an action: <CR> on it changes what the user sees", function()
    local w = start({ threads = true })
    for i = 1, #GOLDEN do
      if i > 1 then
        world.restart()
        world.reset()
        w:serve()
        w:enter()
        setup(w)
      end
      open_review("142")
      wait_eq("the panel", GOLDEN, masked_panel)
      local text = rw.panel_lines()[i]
      rw.focus(assert(rw.panel()), i)
      local before = rw.observe()
      press("<CR>")
      wait_for(("an effect of <CR> on panel line %d %q"):format(i, text), function()
        return not vim.deep_equal(before, rw.observe())
      end)
    end
  end)
end)

describe("panel header and sections", function()
  local CHECKS = {
    { state = "SUCCESS", part = "✓ checks", hl = "LookoutChecksPass" },
    { state = "FAILURE", part = "✗ checks", hl = "LookoutChecksFail" },
    { state = "ERROR", part = "✗ checks", hl = "LookoutChecksFail" },
    { state = "PENDING", part = "● checks", hl = "LookoutChecksPending" },
    { state = "EXPECTED", part = "● checks", hl = "LookoutChecksPending" },
  }
  for _, case in ipairs(CHECKS) do
    it(("FR-031: a %s check rollup reads %q on line 2, highlighted %s"):format(case.state, case.part, case.hl), function()
      start({
        before = function(w)
          w:pr().checks = case.state
        end,
      })
      open_review("142")
      local want = "alice → main · " .. case.part .. " · snapshot"
      wait_eq("line 2", want, function()
        return rw.panel_lines()[2]
      end)
      local _, buf = rw.panel()
      local col = want:find(case.part, 1, true) - 1
      wait_eq("line 2's check highlight", { { col = col, end_col = col + #case.part, hl = case.hl } }, function()
        return rw.hl_marks(assert(buf), 2, "LookoutChecks")
      end)
    end)
  end

  it("FR-031: without a check rollup line 2 has no checks part and no checks highlight", function()
    start({
      before = function(w)
        w:pr().checks = vim.NIL
      end,
    })
    open_review("142")
    wait_eq("line 2", "alice → main · snapshot", function()
      return rw.panel_lines()[2]
    end)
    local _, buf = rw.panel()
    eq({}, rw.hl_marks(assert(buf), 2, "LookoutChecks"))
  end)

  it("FR-031: a rollup on a commit other than the head reads ● checks", function()
    start({
      before = function(w)
        local pr = w:pr()
        pr.checks = "SUCCESS"
        pr.checks_oid = pr.commits[1]
      end,
    })
    open_review("142")
    wait_eq("line 2", "alice → main · ● checks · snapshot", function()
      return rw.panel_lines()[2]
    end)
  end)

  it("FR-031: R re-queries the PR and a PENDING → SUCCESS change updates line 2", function()
    local w = start({
      before = function(w)
        w:pr().checks = "PENDING"
      end,
    })
    open_review("142")
    wait_eq("line 2", "alice → main · ● checks · snapshot", function()
      return rw.panel_lines()[2]
    end)
    w:pr().checks = "SUCCESS"
    w:serve()
    rw.focus_panel("^#142")
    press("R")
    wait_eq("line 2 after R", "alice → main · ✓ checks · snapshot", function()
      return rw.panel_lines()[2]
    end)
  end)

  it("FR-031: a review of the checked-out PR branch ends line 2 with checked out", function()
    start({ checkout = {} })
    open_review()
    wait_eq("line 2", "alice → main · ✓ checks · checked out", function()
      return rw.panel_lines()[2]
    end)
  end)

  it("FR-031: a review on lookout's private checkout ends line 2 with checked out · private", function()
    start()
    open_review("142")
    review("worktree")
    wait_eq("line 2", "alice → main · ✓ checks · checked out · private", function()
      -- the poll spans the reopening: no panel yet is "not yet", the read after it fails on the mismatch
      return rw.panel() ~= nil and rw.panel_lines()[2] or nil
    end, WAIT * 2)
  end)

  it("FR-031: a snapshot review shows the header, then the sections in order, and no optional line", function()
    start()
    open_review("142")
    wait_for("the Commits section", function()
      return rw.section(rw.panel_lines(), "Commits") ~= nil
    end)
    local lines = rw.panel_lines()
    eq({ "#142 Refactor auth", "alice → main · ✓ checks · snapshot", "▸ Description" }, vim.list_slice(lines, 1, 3))
    local rows = {}
    for _, name in ipairs({ "Description", "Files", "Threads", "Pending", "Outdated", "Commits" }) do
      rows[#rows + 1] = rw.section(lines, name) or -1
    end
    local sorted = vim.deepcopy(rows)
    table.sort(sorted)
    eq(sorted, rows, "the sections Description, Files, Threads, Pending, Outdated, Commits in order")
    truthy(not vim.tbl_contains(rows, -1), "every section is present: " .. vim.inspect(lines))
    eq(nil, rw.find(lines, "^⚠"), "no divergence line on a snapshot review")
  end)

  it("FR-031: the Files, Threads, Pending and Outdated sections collapse to their header and expand back", function()
    start({ threads = true })
    open_review("142")
    wait_eq("the panel", GOLDEN, masked_panel)
    for _, s in ipairs({
      { name = "Files", header = "Files  0/7 viewed", entries = 6 },
      { name = "Threads", header = "Threads  1 open · 1 resolved", entries = 2 },
      { name = "Pending", header = "Pending  0 drafts", entries = 0 },
      { name = "Outdated", header = "Outdated  0", entries = 0 },
    }) do
      rw.focus_panel("^" .. vim.pesc(s.header) .. "$")
      press("<CR>")
      wait_eq(s.name .. " collapsed", { "▸ " .. s.header }, function()
        return section_block(rw.panel_lines(), s.name)
      end)
      rw.focus_panel("^▸ " .. vim.pesc(s.header) .. "$")
      press("<CR>")
      wait_for(s.name .. " expanded again", function()
        local block = section_block(rw.panel_lines(), s.name)
        return block[1] == s.header and #block == 1 + s.entries
      end)
    end
  end)
end)

describe("generated files", function()
  it("FR-032: generated files, repository-marked and lockfiles, are collapsed into one panel line by default", function()
    start()
    open_review("142")
    wait_eq("the Files section", FILES_GOLDEN, function()
      return section_block(rw.panel_lines(), "Files")
    end)
  end)

  it("FR-032: <CR> on the generated line lists the generated files, and again hides them", function()
    start()
    open_review("142")
    wait_eq("the Files section", FILES_GOLDEN, function()
      return section_block(rw.panel_lines(), "Files")
    end)
    rw.focus_panel("2 generated")
    press("<CR>")
    wait_for("the generated files listed", function()
      local lines = rw.panel_lines()
      local schema, lock = rw.file(lines, "gen/schema.lua"), rw.file(lines, "package-lock.json")
      return schema ~= nil and lock ~= nil and schema.text == "    M gen/schema.lua  +1 −1" and lock.text == "    M package-lock.json  +1 −1"
    end)
    rw.focus_panel("generated")
    press("<CR>")
    wait_eq("the Files section collapsed again", FILES_GOLDEN, function()
      return section_block(rw.panel_lines(), "Files")
    end)
  end)
end)

describe("inline file pane", function()
  it("AS-025: deleted lines appear as virtual lines above the change and the buffer keeps the head's lines", function()
    start()
    open_review("142")
    local _, buf = open_file("src/auth.lua", HEAD)
    wait_for("the deleted lines above head line 32", function()
      for _, v in ipairs(rw.virt_lines(buf)) do
        local texts = vim.tbl_map(function(s)
          return (s:gsub("%s+$", ""))
        end, v.lines)
        local above_32 = (v.row == 31 and v.above) or (v.row == 30 and not v.above)
        if above_32 and vim.deep_equal({ "local secure = false", "local legacy = 1" }, texts) then
          return true
        end
      end
      return false
    end)
    eq(HEAD, rw.buf_lines(buf), "the buffer holds exactly the head's 62 lines")
  end)

  it("AS-025: added lines are highlighted", function()
    start()
    open_review("142")
    local _, buf = open_file("src/auth.lua", HEAD)
    wait_for("head lines 1, 2 and 47 highlighted as added", function()
      return rw.line_highlighted(buf, 1, "DiffAdd") and rw.line_highlighted(buf, 2, "DiffAdd") and rw.line_highlighted(buf, 47, "DiffAdd")
    end)
    eq(false, rw.line_highlighted(buf, 10, "DiffAdd"), "an unchanged line is not")
    eq(false, rw.line_highlighted(buf, 40, "DiffAdd"), "an unchanged line is not")
  end)

  it("AS-025: changed words inside a line are highlighted", function()
    start()
    open_review("142")
    local _, buf = open_file("src/auth.lua", HEAD)
    -- `local secure = false` became `local secure = true`: only `true` (bytes 15-18) changed
    wait_eq("the word spans of head line 32", { { 15, 19 } }, function()
      return rw.spans(buf, 32, "DiffText")
    end)
  end)

  it("AS-025: runs of unchanged lines beyond 3 lines of context are folded", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    -- hunks at head lines 1-2, 32 and 47: folds 6-28, 36-43 and 51-62
    local function folds()
      local out = {}
      for _, line in ipairs({ 1, 5, 6, 28, 29, 32, 35, 36, 43, 44, 47, 50, 51, 62 }) do
        out[#out + 1] = ("%d:%s"):format(line, rw.foldclosed(win, line) == -1 and "open" or "folded")
      end
      return out
    end
    wait_eq("the folds", {
      "1:open",
      "5:open",
      "6:folded",
      "28:folded",
      "29:open",
      "32:open",
      "35:open",
      "36:folded",
      "43:folded",
      "44:open",
      "47:open",
      "50:open",
      "51:folded",
      "62:folded",
    }, folds)
  end)

  it("FR-033: a file opens inline by default: one pane over the file, no diff windows", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    eq(2, #rw.windows(), "the panel and one pane")
    eq(false, vim.wo[win].diff, "the pane is not a diff window")
  end)

  it("FR-033: the side-by-side mode keeps the cursor line and the folds, and toggles back", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    rw.focus(win, 40)
    press("t")
    wait_for("the side-by-side diff", function()
      local s = rw.split()
      return s ~= nil and vim.wo[s.base].diff and vim.wo[s.head].diff
    end)
    local s = assert(rw.split())
    eq(rw.lines("base", "src/auth.lua"), rw.buf_lines(vim.api.nvim_win_get_buf(s.base)), "base on the left")
    eq(HEAD, rw.buf_lines(vim.api.nvim_win_get_buf(s.head)), "head on the right")
    eq(40, vim.api.nvim_win_get_cursor(s.head)[1], "the cursor line carried over")
    truthy(rw.foldclosed(s.head, 10) ~= -1, "an unchanged run stays folded")
    eq(-1, rw.foldclosed(s.head, 32), "the change stays open")

    vim.api.nvim_set_current_win(s.head)
    press("t")
    wait_for("the inline pane again", function()
      return rw.split() == nil and #rw.windows() == 2
    end)
    local back = assert(rw.pane())
    eq(40, vim.api.nvim_win_get_cursor(back)[1], "the cursor line carried back")
    truthy(rw.foldclosed(back, 10) ~= -1, "the unchanged run is folded inline again")
  end)
end)
