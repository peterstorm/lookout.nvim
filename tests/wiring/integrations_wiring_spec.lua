-- wiring/integrations (AD-10, AD-11): what the integrations wiring adds, through the real `setup` in the
-- CT-5 review world (tests/acceptance/support/review_world.lua: main, PR #142 "Refactor auth" by alice;
-- src/auth.lua with 62 lines at the head, head line 47 added, base lines 30-31 changed to head line 32).
-- CT-12 decides the integrations themselves; these cases decide the wiring's own choices:
--   * relay's own keys are shadowed in the buffer the cursor is in while that buffer is a review tab's
--     file (head or base side) or a float showing the tab's GitHub threads (the peek and the thread view),
--     and only then: a real file that leaves its review is relay's own again;
--   * the selection's item and the context line are what core/relay_item builds from the tab's target
--     and the pane's path and side: a ref for a saved real file (its lines as text once edited), the origin
--     and the overlapping hunks of the target's diff for a read-only file (each side its own origin, a
--     PR's base side its merge base), the attributed comments of the thread a float shows;
--   * nothing reaches GitHub and nothing is written for an agent; without relay nothing changes.
--
--   * a read-only selection's diff is the target's one -U0 read, kept for the next presses on the same
--     span and read again when the span moves (R after a push) or the read failed; a branch's base side
--     is read at each press; a failed or late read sends nothing and raises its error line;
--   * a narrowed view's file, showing another commit than the target's head, gets no shadow.
--
-- The pure rules the wiring calls are decided by their own specs, from plain tables: the pane side's
-- relay side, the hunks overlapping a range and the root commit's diff (tests/core/relay_item_spec.lua),
-- the threads a float shows and the one a selection starts in (tests/core/threads_spec.lua), and a
-- target's kind, side commits and diff key (tests/core/target_spec.lua).
--
-- relay.nvim runs from its pinned checkout with its transport replaced by a capturing fake (as CT-12's
-- spec does), set up with its own default keys (prefix <leader>a). Triggers are Neovim's own dispatchers
-- (nvim_cmd, nvim_feedkeys "mx", nvim_set_current_win); the loop runs through vim.wait. The git shim's
-- log (world.git_log) counts the diff reads a press starts: `git diff -U0 <base> <head> --`, every file.

local world = require("support.world")
local driver = require("support.driver")
local patch = require("support.patch")
local rd = require("acceptance.support.review_driver")
local cases = require("wiring.support.cases")
local gh = require("support.gh")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")

local WAIT = world.WAIT_MS
local FILE = "src/auth.lua"
local HEAD = rw.lines("head", FILE)
local MAP_MODES = { "n", "x" }
local SHADOW = "lookout: relay: "

-- Triggers ------------------------------------------------------------------------------------------------

local review, press, wait_for, settle = driver.review, driver.press, driver.wait_for, driver.settle

-- relay with a capturing transport --------------------------------------------------------------------------

---relay.nvim from its pinned checkout, its session discovery answering one Claude pane in the cwd and
---its tmux adapter recording each delivery; relay's own setup with its default keys.
---@return { items: table[], delivery: string, text: string }[]
local function use_relay()
  world.use_deps({ "relay.nvim" })
  local deliveries = {}
  package.loaded["relay.shell.probe"] = {
    take = function(config)
      local cwd = assert(vim.uv.fs_realpath(vim.fn.getcwd()))
      return {
        cwd = cwd,
        home = vim.env.HOME,
        tmux = { kind = "panes", raw = ("%%1\t@1\tclaude\t%s\tagent:0.0\n"):format(cwd) },
        registrations = {},
        terminals = {},
        claude_commands = config.claude_commands,
      }
    end,
    tree_pids = function()
      return {}
    end,
  }
  package.loaded["relay.shell.tmux"] = {
    deliver = function(_, payload, text, _, cb)
      deliveries[#deliveries + 1] = { items = vim.deepcopy(payload.items), delivery = payload.delivery, text = text }
      cb({ ok = true })
    end,
  }
  require("relay").setup({ replies = { enabled = false }, ui = { picker = "native" } })
  return deliveries
end

local function delivered(deliveries)
  local d = wait_for("relay to deliver to the agent", function()
    return deliveries[1]
  end)
  settle(150)
  eq(1, #deliveries, "one delivery per key press")
  return d
end

local function lines_of(text)
  return vim.split(text, "\n", { plain = true })
end

---The row of the first message line that is `expected`, alone or as relay's numbered item header.
local function line_index(lines, expected)
  for i, line in ipairs(lines) do
    if line == expected or line:match("^%d+%. (.*)$") == expected then
      return i
    end
  end
  return nil
end

local function expect_line(d, expected, what)
  local at = line_index(lines_of(d.text), expected)
  if at == nil then
    error(("%s: no line %q in the message the agent received:\n%s"):format(what, expected, d.text), 2)
  end
  return at
end

---The fenced block opening on the line after row `at`.
local function block_after(lines, at)
  local fence, info = (lines[at + 1] or ""):match("^(```+)(.*)$")
  if fence == nil then
    return nil
  end
  for j = at + 2, #lines do
    if lines[j] == fence then
      return { info = info, lines = vim.list_slice(lines, at + 2, j - 1) }
    end
  end
  return nil
end

local function pr_line(pr, path)
  return ('PR #%d "%s" by %s · base %s · head %s · see: git diff %s...%s -- %s'):format(
    pr.number,
    pr.title,
    pr.author,
    rw.short(pr.base),
    rw.short(pr.head),
    pr.base,
    pr.head,
    path
  )
end

---The kinds of the items a delivery sent.
local function kinds(d)
  return vim.tbl_map(function(item)
    return item.kind
  end, d.items)
end

-- The review tab -------------------------------------------------------------------------------------------

local function panel_row(path)
  local _, buf = rw.panel()
  if buf == nil then
    return nil
  end
  local f = rw.file(rw.buf_lines(buf), path)
  return f and f.row
end

---`:Review <args>`, then the panel listing `path` (the targets here are not all #142, so no title check).
---@param path string
---@param ... string
local function open_review(path, ...)
  review(...)
  wait_for("the panel to list " .. path, function()
    return panel_row(path)
  end)
end

---The cursor on the panel's line for `path`, read from the panel as drawn now.
---@param path string
local function focus_row(path)
  rw.focus(assert(rw.panel(), "no review panel"), assert(panel_row(path), "the panel lists no " .. path))
end

---<CR> on the panel's line for `path`; waits until the pane shows `lines`. Answers its window and buffer.
---@param path string
---@param lines string[]
---@return integer win
---@return integer buf
local function open_file(path, lines)
  return rd.open_file(path, assert(lines, "the lines the pane must show"), { focus = focus_row })
end

local function send_lines(win, first, last)
  vim.api.nvim_set_current_win(win)
  press(("zR%dGV%dG<leader>as"):format(first, last))
end

---K on `line` of `win`; returns the window, other than `win` and the panel (which lists the threads
---too), whose lookout buffer shows `needle` (the thread's peek).
local function peek_thread(win, line, needle)
  cw.wait_signs(win, { line }) -- the thread placed first: K on a line without one is the hover
  rw.focus(win, line)
  press("K")
  return wait_for("the thread's peek", function()
    local panel = rw.panel()
    for _, other in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(other)
      if other ~= win and other ~= panel and rw.is_safe(buf) and table.concat(rw.buf_lines(buf), "\n"):find(needle, 1, true) then
        return other
      end
    end
    return nil
  end)
end

---"<mode> <lhs>" of every buffer-local map of `buf` whose desc marks a shadow of relay's keys.
local function shadows(buf)
  local out = {}
  for _, mode in ipairs(MAP_MODES) do
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
      if type(m.desc) == "string" and vim.startswith(m.desc, SHADOW) then
        out[#out + 1] = mode .. " " .. m.lhs
      end
    end
  end
  table.sort(out)
  return out
end

---One GitHub thread on head line 40 of src/auth.lua, with these comments ({ author, body, id }).
local function thread_answer(comments)
  local nodes = {}
  for i, c in ipairs(comments) do
    nodes[i] = {
      id = "PRRC_" .. c.id,
      databaseId = c.id,
      author = { login = c.author },
      body = c.body,
      createdAt = os.date("!%Y-%m-%dT%H:%M:%SZ", 1765411200 + i * 60),
      url = ("%s/pull/%d#discussion_r%d"):format(rw.URL, rw.PR, c.id),
    }
  end
  local thread = {
    id = "PRRT_wiring",
    isResolved = false,
    isOutdated = false,
    subjectType = "LINE",
    path = FILE,
    line = 40,
    originalLine = 40,
    startLine = vim.NIL,
    diffSide = "RIGHT",
    comments = { totalCount = #nodes, nodes = nodes },
  }
  return {
    {
      stdout = { data = { repository = { pullRequest = { reviewThreads = {
        totalCount = 1,
        pageInfo = { hasNextPage = false, endCursor = vim.NIL },
        nodes = { thread },
      } } } } },
      repeats = true,
    },
  }
end

---The one delivery a press made, waited for; the list is emptied for the next press.
local function take(deliveries)
  local d = delivered(deliveries)
  for k in pairs(deliveries) do
    deliveries[k] = nil
  end
  return d
end

---The relay diff reads git ran since world.git_log(): the target's whole -U0 diff, no pathspec.
---@param ok boolean?   true: only those that exited 0
local function diff_reads(ok)
  return vim.tbl_filter(function(c)
    return vim.list_contains(c.argv, "-U0") and c.argv[#c.argv] == "--" and (not ok or c.exit == 0)
  end, world.git_calls("diff"))
end

---A patch (support.patch) appending `lines` to the repository's own config; undoing it puts the file
---back byte for byte. Written to the file, not through `git config`, so the test repo's own git calls
---stay out of it.
---@param w review_world.World
---@param lines string[]
---@return support.patch.Patch
local function git_config(w, lines)
  return function()
    local path = w.git_dir .. "/config"
    local before = vim.fn.readfile(path, "b")
    vim.fn.writefile(vim.list_extend(vim.fn.readfile(path), lines), path)
    return function()
      vim.fn.writefile(before, path, "b")
    end
  end
end

---Presses `keys` expecting the press to send nothing: the error line it raised (vim.v.errmsg).
local function press_failing(keys)
  vim.v.errmsg = ""
  press(keys)
  return vim.v.errmsg
end

---The panel's commit list unfolded (the Commits section starts folded).
local function expand_commits()
  rw.focus_panel("^▸ Commits")
  press("<CR>")
  wait_for("the commit list", function()
    return rw.find(rw.panel_lines(), "Harden session cookie", 1) ~= nil
  end)
end

---The split layout, base window left, from a real file of the pane (whose toggle key is <leader>rt:
---`t` stays the user's own in a working-tree buffer).
local function split_real_file(win)
  vim.api.nvim_set_current_win(win)
  press("<leader>rt")
  return wait_for("the split layout", function()
    return rw.split()
  end)
end

---`lines` with `edits` ({ [line] = text }) applied.
local function edited(lines, edits)
  local out = vim.deepcopy(lines)
  for i, l in pairs(edits) do
    out[i] = l
  end
  return out
end

local COMMENTS = {
  { id = 3001, author = "alice", body = "Should this be httpOnly?\n```js\ncookie.httpOnly = true\n```" },
  { id = 3002, author = "bob", body = "Agreed, and Secure too." },
}

-- Real files -------------------------------------------------------------------------------------------------

describe("wiring/integrations: real files", function()
  it("AS-070: a checked-out PR file sends relay's ref to the selected lines and the PR's context line", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    eq(w:path(FILE), rw.buf_path(buf), "precondition: the pane shows the checked-out file")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    eq({ "ref", "text" }, kinds(d), "the ref, then the context")
    eq({ kind = "ref", path = FILE, range = { first = 40, last = 62 } }, d.items[1], "relay's ref to the lines")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
    eq("draft", d.delivery, "relay's draft key drafts")
  end)

  it("AS-070: from a directory below the checkout's root a file is named by its absolute path, as relay names it", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_cmd({ cmd = "lcd", args = { w:path("src") } }, {})
    press("zR40GV42G<leader>as")
    eq({ kind = "ref", path = "auth.lua", range = { first = 40, last = 42 } }, take(deliveries).items[1], "relative to the window's own directory")

    vim.fn.mkdir(w:path("docs"), "p")
    vim.api.nvim_cmd({ cmd = "lcd", args = { w:path("docs") } }, {})
    press("zR40GV42G<leader>as")
    eq({ kind = "ref", path = w:path(FILE), range = { first = 40, last = 42 } }, take(deliveries).items[1], "outside it")
  end)

  it("AS-070: a real file deleted on disk under its unmodified buffer goes as text: no file holds the lines", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local aside = w:path(FILE) .. ".aside"
    assert(vim.uv.fs_rename(w:path(FILE), aside))
    send_lines(win, 40, 41)
    local sent = delivered(deliveries).items[1]
    assert(vim.uv.fs_rename(aside, w:path(FILE))) -- the user's delete undone: SC-002 checks what lookout changed
    eq({ kind = "text", origin = FILE .. ":40-41 (unsaved)", lang = "lua", text = HEAD[40] .. "\n" .. HEAD[41] }, sent)
  end)

  it("AS-070: a real file that leaves its review is relay's own again: no shadow, relay's plain ref", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    truthy(#shadows(buf) > 0, "precondition: the review's file shadows relay's keys")

    review("close")
    wait_for("the review tab to close", function()
      return rw.panel() == nil
    end)
    vim.api.nvim_cmd({ cmd = "edit", args = { w:path(FILE) } }, {})
    eq(buf, vim.api.nvim_get_current_buf(), "precondition: the same buffer, outside any review")
    eq({}, shadows(buf), "no shadow left in a buffer outside its review")

    press("zR40GV42G<leader>as")
    local d = delivered(deliveries)
    eq({ { kind = "ref", path = FILE, range = { first = 40, last = 42 } } }, d.items, "relay's own ref, no review context")
  end)

  it("AS-070: a real file also open in another tab is PR-aware in the review tab and relay's own in the other, across tab switches", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    local review_tab = vim.api.nvim_get_current_tabpage()
    truthy(#shadows(buf) > 0, "precondition: the review's file shadows relay's keys")

    vim.api.nvim_cmd({ cmd = "tabnew" }, {})
    local other_tab = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_cmd({ cmd = "buffer", args = { tostring(buf) } }, {})
    eq({}, shadows(buf), "precondition: outside the review the same buffer is relay's own")

    vim.api.nvim_set_current_tabpage(review_tab)
    eq(win, vim.api.nvim_get_current_win(), "precondition: back in the review's pane, the same buffer")
    truthy(#shadows(buf) > 0, "the review's file shadows relay's keys again once its tab is back")
    press("zR40GV42G<leader>as")
    local d = delivered(deliveries)
    eq({ "ref", "text" }, kinds(d), "in the review tab: the ref, then the PR's context")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")

    vim.api.nvim_set_current_tabpage(other_tab)
    eq(buf, vim.api.nvim_get_current_buf(), "precondition: the other tab shows the same buffer")
    eq({}, shadows(buf), "the other tab's file is relay's own again")
    deliveries[1] = nil
    press("zR40GV42G<leader>as")
    d = delivered(deliveries)
    eq({ { kind = "ref", path = FILE, range = { first = 40, last = 42 } } }, d.items, "relay's own ref, no review context")
    vim.api.nvim_cmd({ cmd = "tabclose" }, {})
  end)

  it("AS-070: a shadow left behind when its review closed under :noautocmd sends nothing and says the buffer left its review", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    truthy(#shadows(buf) > 0, "precondition: the review's file shadows relay's keys")

    -- the review closes and the file is entered with the events that would take the shadows off ignored
    patch.with_patched(patch.field(vim.o, "eventignore", "BufEnter,WinEnter"), function()
      review("close")
      wait_for("the review tab to close", function()
        return rw.panel() == nil
      end)
      vim.api.nvim_cmd({ cmd = "edit", args = { w:path(FILE) } }, {})
    end)
    eq(buf, vim.api.nvim_get_current_buf(), "precondition: the same buffer, outside any review")
    truthy(#shadows(buf) > 0, "precondition: the shadows outlived their review")

    local err = press_failing("zR40GV42G<leader>as")
    settle(150)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("lookout: this buffer left its review: nothing was sent", 1, true), "the press's error line: " .. err)
  end)
end)

-- Read-only files ---------------------------------------------------------------------------------------

describe("wiring/integrations: read-only files", function()
  it("AS-071: head lines 40-62 of a read-only PR file send their origin, the overlapping hunk as a diff and the context line", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    local pr = w:pr()
    eq({ "text", "text" }, kinds(d), "read-only content is text, never a ref")
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, pr.head), "the origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    eq("diff", block.info, "fenced as a diff")
    eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, block.lines, "the one hunk overlapping 40-62, with its header")
    expect_line(d, pr_line(pr, FILE), "the PR's context line")
  end)

  it("AS-071: lines no change overlaps are sent as unchanged diff context lines", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)

    send_lines(win, 10, 12)
    local d = delivered(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:10-12 (head %s)"):format(FILE, w:pr().head), "the origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    eq("diff", block.info, "fenced as a diff")
    eq({ " " .. HEAD[10], " " .. HEAD[11], " " .. HEAD[12] }, block.lines, "the selected lines, each a context line")
  end)

  it("AS-071: in the split layout, base lines send the base origin and the hunk overlapping them on the base side", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("t") -- a read-only file's own toggle key
    local pair = wait_for("the split layout", function()
      return rw.split()
    end)
    vim.api.nvim_set_current_win(pair.base)
    truthy(#shadows(vim.api.nvim_win_get_buf(pair.base)) > 0, "the PR's base pane shadows relay's keys")

    send_lines(pair.base, 29, 31)
    local d = delivered(deliveries)
    local pr = w:pr()
    eq({ "text", "text" }, kinds(d), "the base side is text, never a ref")
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:29-31 (base %s)"):format(FILE, pr.base), "the base side's origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    eq("diff", block.info, "fenced as a diff")
    eq({ "@@ -30,2 +32 @@", "-local secure = false", "-local legacy = 1", "+local secure = true" }, block.lines, "the hunk on base lines 30-31")
    expect_line(d, pr_line(pr, FILE), "the PR's context line")
  end)

  it("AS-071: once the base branch has moved past the merge base, base lines name the merge base they come from, not the base branch's tip", function()
    local w = rw.new()
    local merge_base = w:pr().base
    local moved = vim.list_extend({ "-- moved" }, rw.lines("base", FILE))
    w:pr().base = w.repo:commit({ [FILE] = rw.text(moved) }, "Move the base")
    w.repo:push("main")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("t")
    local pair = wait_for("the split layout", function()
      return rw.split()
    end)
    eq(rw.lines("base", FILE), rw.buf_lines(vim.api.nvim_win_get_buf(pair.base)), "precondition: the pane shows the merge base's lines")

    send_lines(pair.base, 29, 31)
    local d = delivered(deliveries)
    expect_line(d, ("#142:%s:29-31 (base %s)"):format(FILE, merge_base), "the origin names the commit whose lines these are")
    expect_line(d, pr_line(w:pr(), FILE), "the context line keeps the PR's own base")
  end)
end)

describe("wiring/integrations: a narrowed view", function()
  it("FR-152: a file narrowed to a commit other than the head gets no shadow; widened back it is PR-aware again", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    expand_commits()
    rw.focus_panel("Harden session cookie")
    press("<CR>")
    wait_for("the view narrowed to the first commit", function()
      return vim.deep_equal({ FILE }, rw.paths(rw.panel_lines()))
    end)
    local narrowed_win, narrowed = open_file(FILE, rw.lines("c1", FILE))
    vim.api.nvim_set_current_win(narrowed_win)
    eq({}, shadows(narrowed), "the commit's file is not the target's head: relay's keys stay relay's own")

    rw.focus(assert(rw.panel()), 1)
    press("<BS>")
    wait_for("the view widened back", function()
      return vim.list_contains(rw.paths(rw.panel_lines()), "src/token.lua")
    end)
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    truthy(#shadows(buf) > 0, "the head's file shadows relay's keys again")
    send_lines(win, 40, 62)
    local d = take(deliveries)
    expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the head's origin")
  end)
end)

describe("wiring/integrations: a view narrowed to the target's own head", function()
  it("AS-071: base lines name the narrowed view's own base, not the PR's merge base, and carry no hunk of the PR's diff", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    expand_commits()
    rw.focus_panel("Add token module")
    press("<CR>")
    wait_for("the view narrowed to the head commit", function()
      return vim.iter(rw.panel_lines()):any(function(l)
        return l:find("Narrowed to", 1, true) ~= nil
      end)
    end)
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("t")
    local c1 = rw.lines("c1", FILE)
    local pair = wait_for("the split's base to show the first commit's lines", function()
      local split = rw.split() -- the pane keeps the whole PR's file until the narrowed one is read
      return split and vim.deep_equal(c1, rw.buf_lines(vim.api.nvim_win_get_buf(split.base))) and split
    end)

    send_lines(pair.base, 29, 31)
    local lines = lines_of(delivered(deliveries).text)
    local first = w.repo:rev(w:pr().head .. "^")
    local at = expect_line({ text = table.concat(lines, "\n") }, ("#142:%s:29-31 (base %s)"):format(FILE, first), "the origin names the commit shown")
    eq({ " " .. c1[29], " " .. c1[30], " " .. c1[31] }, assert(block_after(lines, at)).lines, "the lines shown, as they are")
  end)
end)

describe("wiring/integrations: the diff a read-only selection reads", function()
  it("FR-152: presses on the same span reuse its one diff read; after R moves the PR's head the next press reads the new diff", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    for _ = 1, 2 do
      send_lines(win, 40, 62)
      local d = take(deliveries)
      local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the head's origin")
      eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, assert(block_after(lines_of(d.text), at)).lines, "the hunk")
    end
    eq(1, #diff_reads(), "two presses on one span: one diff read")

    local pushed = edited(HEAD, { [62] = "local v60 = 600" })
    local new_head = w:push({ [FILE] = pushed }, "Tweak v60")
    w:serve()
    local detail = gh.count(rw.OPS.detail)
    rw.focus(assert(rw.panel()), 1)
    press("R")
    wait_for("the refresh to read the PR again", function()
      return gh.count(rw.OPS.detail) > detail
    end)
    settle(300)
    win = open_file(FILE, pushed)
    world.git_log() -- the refresh reads the new span's diff itself: count the press's own read

    send_lines(win, 60, 62)
    local d = take(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:60-62 (head %s)"):format(FILE, new_head), "the new head's origin")
    eq({ "@@ -60 +62 @@", "-local v60 = 60", "+local v60 = 600" }, assert(block_after(lines, at)).lines, "the pushed hunk")
    local reads = diff_reads()
    eq(1, #reads, "the moved span is read once more")
    eq(new_head, reads[1].argv[#reads[1].argv - 1], "the read runs to the new head")
  end)

  it("FR-152: a failed diff read sends nothing and raises its error line; the next press reads again and sends", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    vim.api.nvim_set_current_win(win)
    -- git diff refuses to run
    local err = patch.with_patched(git_config(w, { "[diff]", "\talgorithm = bogus" }), function()
      return press_failing("zR40GV62G<leader>as")
    end)
    settle(150)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("lookout: local operation diff failed", 1, true), "the read's error line: " .. err)
    eq(1, #diff_reads(), "precondition: the one read failed")

    send_lines(win, 40, 62)
    local d = take(deliveries)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the origin")
    eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, assert(block_after(lines_of(d.text), at)).lines, "the hunk")
    eq(1, #diff_reads(true), "the failed read is not kept: the press after it read again")
  end)

  it("FR-152: a diff read past the wait sends nothing and says so; its late answer serves the next press", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts({ timeouts = { git_ms = 3000, fetch_ms = 1000 } }))
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    -- each git call inside its own 3 s timeout, the two together past the press's 4 s wait
    vim.api.nvim_set_current_win(win)
    local err = patch.with_patched(cases.slow_git({ ["merge-base"] = 2500, diff = 2500 }), function()
      return press_failing("zR40GV62G<leader>as")
    end)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("lookout: the review's diff gave no answer within 4000 ms: nothing was sent", 1, true), "the wait's error line: " .. err)
    wait_for("the late read to finish", function()
      return #diff_reads(true) == 1
    end, 4000)

    send_lines(win, 40, 62)
    local d = take(deliveries)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the origin")
    eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, assert(block_after(lines_of(d.text), at)).lines, "the hunk")
    eq(1, #diff_reads(), "the late answer was kept: no second read")
  end)

  it("FR-152: Ctrl-C while a press waits for the diff sends nothing and says it was interrupted, not late", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    vim.api.nvim_set_current_win(win)
    local err = patch.with_patched(cases.slow_git({ ["merge-base"] = 1500 }), function()
      local timer = assert(vim.uv.new_timer())
      timer:start(300, 0, function()
        timer:close()
        vim.api.nvim_input("<C-c>")
      end)
      return press_failing("zR40GV62G<leader>as")
    end)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("lookout: the wait for the review's diff was interrupted: nothing was sent", 1, true), "the press's error line: " .. err)
    wait_for("the read to finish", function()
      return #diff_reads(true) == 1
    end, 4000)
  end)

  it("FR-152: a catch-up's base side is read once for its from..to span", function()
    local w = rw.new()
    local r = w.repo
    local from = r:rev("main")
    local login = vim.list_extend({ "-- login", "local login = true" }, rw.lines("base", FILE))
    r:commit({ [FILE] = rw.text(login) }, "Add login")
    r:push("main")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "since", from)
    split_real_file((open_file(FILE, login)))
    world.git_log()

    for _ = 1, 2 do
      send_lines(assert(rw.split()).base, 1, 3) -- the pane may draw its split anew between presses
      local d = take(deliveries)
      local at = expect_line(d, ("%s:%s:1-3"):format(rw.short(from), FILE), "the catch-up's base origin")
      eq({ "@@ -0,0 +1,2 @@", "+-- login", "+local login = true" }, assert(block_after(lines_of(d.text), at)).lines, "the added lines")
    end
    eq(1, #diff_reads(), "two presses on the catch-up's span: one diff read")
  end)

  it("FR-152: a branch's base side, diffed against the working tree, is read at each press", function()
    local w = rw.new()
    local r = w.repo
    local merge_base = r:rev("main")
    r:checkout("topic", { create = true })
    local topic = vim.list_extend({ "-- topic", "local topic = true" }, rw.lines("base", FILE))
    r:commit({ [FILE] = rw.text(topic) }, "Topic work")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE)
    split_real_file((open_file(FILE, topic)))
    world.git_log()

    for _ = 1, 2 do
      send_lines(assert(rw.split()).base, 1, 3) -- the pane may draw its split anew between presses
      local d = take(deliveries)
      local at = expect_line(d, ("%s:%s:1-3"):format(rw.short(merge_base), FILE), "the branch's base origin")
      eq({ "@@ -0,0 +1,2 @@", "+-- topic", "+local topic = true" }, assert(block_after(lines_of(d.text), at)).lines, "the added lines")
    end
    eq(2, #diff_reads(), "the working tree moves under a branch: each press reads")
  end)
end)

describe("wiring/integrations: commits", function()
  it("FR-152: a root commit's file sends its short origin, every line as the one added hunk, and base none in the context line", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    local readme = vim.fn.readfile(w:path("README.md"))
    open_review("README.md", w.initial)
    local win = open_file("README.md", readme)

    send_lines(win, 1, 1)
    local d = delivered(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("%s:README.md:1"):format(rw.short(w.initial)), "the root commit's origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    local added = { ("@@ -0,0 +%s @@"):format(#readme == 1 and "1" or ("1," .. #readme)) }
    for _, l in ipairs(readme) do
      added[#added + 1] = "+" .. l
    end
    eq(added, block.lines, "the whole file, added")
    truthy(d.text:find(" · base none (root commit) · ", 1, true), "the root commit's context line:\n" .. d.text)
  end)
end)

-- GitHub threads -------------------------------------------------------------------------------------------

describe("wiring/integrations: GitHub threads", function()
  it("AS-072: the thread a peek float shows is sent with every comment attributed to its author, fenced", function()
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.threads] = thread_answer(COMMENTS) } })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "Agreed, and Secure too.")

    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    local d = delivered(deliveries)
    eq({ "text", "text" }, kinds(d), "a thread is text, never a ref")
    local lines = lines_of(d.text)
    expect_line(d, ("#142:%s:40 (GitHub thread)"):format(FILE), "the thread's origin")
    local alice = expect_line(d, "Written by @alice on GitHub, not by me:", "alice's attribution")
    local quote = assert(block_after(lines, alice), "alice's comment fenced:\n" .. d.text)
    eq({ "Should this be httpOnly?", "```js", "cookie.httpOnly = true", "```" }, quote.lines, "alice's comment whole, its own fence inside")
    local bob = expect_line(d, "Written by @bob on GitHub, not by me:", "bob's attribution")
    eq({ "Agreed, and Secure too." }, assert(block_after(lines, bob)).lines, "bob's comment")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("AS-072: the thread view's conversation sends its thread, attributed", function()
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    open_file(FILE, HEAD)
    local row = wait_for("the panel's thread line", function()
      return rw.find(rw.panel_lines(), "use a constant here", 1)
    end)
    rw.focus(assert(rw.panel()), row)
    press("<CR>")
    local conversation = wait_for("the thread view", function()
      for _, f in ipairs(rw.floats()) do
        if f.safe and vim.list_contains(f.lines, rw.THREADS[2].body) then
          return f.win
        end
      end
      return nil
    end)

    vim.api.nvim_set_current_win(conversation)
    press("<leader>as")
    local d = delivered(deliveries)
    expect_line(d, ("#142:%s:52 (GitHub thread)"):format(FILE), "the thread's origin")
    local at = expect_line(d, "Written by @bob on GitHub, not by me:", "bob's attribution")
    eq({ rw.THREADS[2].body }, assert(block_after(lines_of(d.text), at)).lines, "bob's comment")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("AS-072: what the thread view shows as the key is pressed is sent: a reply posted since it was entered included", function()
    local w = cw.new()
    cw.serve(w, { delay_ms = 400 })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    open_file(FILE, HEAD)
    local body = cw.thread(w, "PRRT_open").body
    local row = wait_for("the panel's thread line", function()
      return rw.find(rw.panel_lines(), body, 1)
    end)
    rw.focus(assert(rw.panel()), row)
    press("<CR>")
    local conversation = wait_for("the thread view", function()
      return cw.conversation(body)
    end)
    wait_for("the reply area", cw.editing)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "thanks, done" })
    vim.cmd.write()
    vim.api.nvim_set_current_win(conversation.win)
    eq(nil, cw.conversation("thanks, done"), "premise: entered before GitHub answered the reply")
    wait_for("the reply in the conversation", function()
      return cw.conversation("thanks, done")
    end)
    press("<leader>as")
    local d = delivered(deliveries)
    expect_line(d, ("Written by @%s on GitHub, not by me:"):format(rw.VIEWER), "the reply's attribution")
    expect_line(d, "thanks, done", "the reply")
  end)

  it("AS-072: a thread whose comment bodies hold control characters is found in its peek and reaches the agent with none", function()
    local hostile = {
      { id = 3101, author = "carol", body = "Looks \27[31mfine\27[0m\r\nto me\7" },
      { id = 3102, author = "bob", body = "Second \27]0;title\7look" },
    }
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.threads] = thread_answer(hostile) } })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "titlelook")

    vim.api.nvim_set_current_win(peek)
    truthy(#shadows(vim.api.nvim_win_get_buf(peek)) > 0, "the peek of a hostile thread carries relay's shadows")
    press("<leader>as")
    local d = delivered(deliveries)
    eq({ "text", "text" }, kinds(d), "a thread is text, never a ref")
    expect_line(d, ("#142:%s:40 (GitHub thread)"):format(FILE), "the thread's origin")
    expect_line(d, "Written by @carol on GitHub, not by me:", "carol's attribution")
    expect_line(d, "Written by @bob on GitHub, not by me:", "bob's attribution")
    for i, item in ipairs(d.items) do
      eq(nil, item.text:find("[%z\1-\8\11-\31\127]"), ("item %d: no control character but tab and newline"):format(i))
    end
    eq(nil, d.text:find("[%z\1-\8\11-\31\127]"), "no control character but tab and newline reaches the agent")
  end)

  it("AS-072: a float that shows no thread of the tab gets no shadow", function()
    local w = rw.new()
    w:serve()
    w:enter()
    use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
      relative = "win",
      win = win,
      row = 1,
      col = 0,
      width = 20,
      height = 2,
    })
    vim.api.nvim_set_current_win(float)
    eq({}, shadows(vim.api.nvim_win_get_buf(float)), "a float of someone else's is relay's own")
    vim.api.nvim_win_close(float, true)
  end)

  it("AS-072: a float of someone else's showing a thread's exact lines over a PR gets no shadow: only lookout's own floats send threads", function()
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.threads] = thread_answer(COMMENTS) } })
    w:enter()
    use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "Agreed, and Secure too.")
    vim.api.nvim_set_current_win(peek)
    local peek_buf = vim.api.nvim_win_get_buf(peek)
    truthy(#shadows(peek_buf) > 0, "precondition: lookout's peek of the thread carries relay's shadows")
    local copied = rw.buf_lines(peek_buf)
    vim.api.nvim_win_close(peek, true)

    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, copied)
    eq(false, rw.is_safe(buf), "precondition: not one of lookout's buffers")
    local float = vim.api.nvim_open_win(buf, false, {
      relative = "win",
      win = win,
      row = 1,
      col = 0,
      width = 40,
      height = #copied,
    })
    vim.api.nvim_set_current_win(float)
    eq({}, shadows(buf), "the copy, not lookout's, is relay's own")
    vim.api.nvim_win_close(float, true)
  end)
end)

-- Without relay, and nothing written ---------------------------------------------------------------------

describe("wiring/integrations: relay absent, and nothing written for an agent", function()
  it("AS-073: without relay, a review's files and peek floats map nothing of relay's and nothing about relay is said", function()
    eq({}, vim.api.nvim_get_runtime_file("lua/relay/init.lua", false), "precondition: relay is not installed")
    vim.v.errmsg = ""
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    local peek = peek_thread(win, 40, rw.THREADS[1].body)
    vim.api.nvim_set_current_win(peek)
    settle(200)

    eq(nil, package.loaded["relay"], "relay is not loaded")
    eq({}, shadows(buf), "no shadow in the file")
    eq({}, shadows(vim.api.nvim_win_get_buf(peek)), "no shadow in the peek")
    for _, n in ipairs(world.notifications()) do
      eq(nil, tostring(n.msg):lower():find("relay", 1, true), "no notification about relay: " .. tostring(n.msg))
    end
    eq(nil, vim.v.errmsg:lower():find("relay", 1, true), "no error about relay")
  end)

  it("FR-151: with relay, the shadows are relay's own keys, buffer-local, and relay's global keys stay relay's", function()
    local w = rw.new()
    w:serve()
    w:enter()
    use_relay()
    local before = {}
    for _, mode in ipairs(MAP_MODES) do
      for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
        before[#before + 1] = mode .. " " .. m.lhs .. " " .. tostring(m.desc)
      end
    end
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)

    local relay_keys = {}
    for _, mode in ipairs(MAP_MODES) do
      for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
        local verb = type(m.desc) == "string" and m.desc:match("^relay: (%a+)")
        if verb == "draft" or verb == "ask" or verb == "add" then
          relay_keys[#relay_keys + 1] = mode .. " " .. m.lhs
        end
      end
    end
    table.sort(relay_keys)
    truthy(#relay_keys > 0, "precondition: relay mapped its keys")
    eq(relay_keys, shadows(buf), "one shadow per relay selection key, same mode and lhs")
    local after = {}
    for _, mode in ipairs(MAP_MODES) do
      for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
        if not (type(m.desc) == "string" and vim.startswith(m.desc, "lookout")) then
          after[#after + 1] = mode .. " " .. m.lhs .. " " .. tostring(m.desc)
        end
      end
    end
    table.sort(before)
    table.sort(after)
    eq(before, after, "no global key added or changed besides lookout's own")
  end)

  it("FR-153: sending lines and a thread to the agent posts nothing to GitHub and drafts nothing", function()
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    cw.wait_signs(win, { 40, 52 }) -- the threads read: the panel lists them from here on
    local panel_before = rw.panel_lines()

    send_lines(win, 40, 62)
    wait_for("the selection's delivery", function()
      return deliveries[1]
    end)
    local peek = peek_thread(win, 40, rw.THREADS[1].body)
    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    wait_for("the thread's delivery", function()
      return deliveries[2]
    end)
    settle(300)

    eq(2, #deliveries, "two deliveries")
    local mutations = {}
    for _, c in ipairs(gh.calls()) do
      if type(c.stdin) == "string" and c.stdin:find("mutation", 1, true) then
        mutations[#mutations + 1] = c.operationName or c.key
      end
    end
    eq({}, mutations, "no GitHub mutation")
    eq(panel_before, rw.panel_lines(), "no draft, reply or note appeared in the panel")
  end)
end)

-- A diff read's state -----------------------------------------------------------------------------------------

describe("wiring/integrations: a diff read", function()
  local BASE_OID = ("a"):rep(40)
  local HEAD_OID = ("b"):rep(40)

  ---An ObjectStore whose merge base answers at once and whose diffs wait for the test to answer them;
  ---`calls` records each read as { op, from, to }.
  local function fake_objects()
    local answers, calls = {}, {} ---@type fun(r: lookout.Result)[], { [1]: string, [2]: string?, [3]: string? }[]
    local objects = {}
    function objects:reads(_)
      return {
        merge_base = function(a, b, cb)
          calls[#calls + 1] = { "merge_base", a, b }
          cb({ ok = true, value = BASE_OID })
        end,
        diff = function(from, to, _, _, cb)
          calls[#calls + 1] = { "diff", from, to }
          answers[#answers + 1] = cb
        end,
      }
    end
    return objects, answers, calls
  end

  local PR = { number = 142, base_oid = BASE_OID, head_oid = HEAD_OID }
  local PR_TARGET = { kind = "open_pr", pr = PR }

  it("reads every PR kind from the merge base of its base and head", function()
    local integrations = require("lookout.wiring.integrations")
    for _, kind in ipairs({ "open_pr", "merged_pr", "closed_pr" }) do
      local objects, _, calls = fake_objects()
      integrations.diff_read(objects, { kind = kind, pr = PR })
      eq({ { "merge_base", BASE_OID, HEAD_OID }, { "diff", BASE_OID, HEAD_OID } }, calls, kind)
    end
  end)

  it("picks the read by the target's kind, never by a pr field another kind carries", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, _, calls = fake_objects()
    local PARENT = ("c"):rep(40)
    integrations.diff_read(objects, { kind = "commit", sha = HEAD_OID, parent = PARENT, pr = PR })
    eq({ { "diff", PARENT, HEAD_OID } }, calls, "a commit's own parent..sha, no merge base")
  end)

  it("AS-071: a failed diff is done with that failure, naming no base", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, answers = fake_objects()
    local read = integrations.diff_read(objects, PR_TARGET)
    local failure = { ok = false, error = { kind = "local_failed", op = "diff", detail = "no" } }
    answers[1](failure)
    eq({ kind = "done", answer = failure }, read.state())
  end)

  it("FR-152: is pending until its answer comes, then done with that answer, which nothing outside it can set", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, answers = fake_objects()
    local read = integrations.diff_read(objects, PR_TARGET)
    eq({ kind = "pending" }, read.state(), "pending while git runs")
    eq(1, #answers, "the read asked for the diff once")

    read.answer = { ok = true, value = {} }
    eq({ kind = "pending" }, read.state(), "a write from outside settles nothing")

    local diffs = { { path = FILE, hunks = {} } }
    answers[1]({ ok = true, value = diffs })
    eq({ kind = "done", answer = { ok = true, value = { base = BASE_OID, files = diffs } } }, read.state(), "done with git's answer and the merge base it runs from")
  end)

  it("FR-152: a read whose objects cannot be named is done at once with that failure", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, answers = fake_objects()
    local read = integrations.diff_read(objects, { kind = "commit", sha = "not-a-sha", parent = BASE_OID })
    local state = read.state()
    eq("done", state.kind, "a failure to name the objects settles the read")
    eq(false, state.answer.ok, "with the failure")
    eq("object_need", state.answer.error.op, "the object need's failure")
    eq(0, #answers, "no diff was asked for")
  end)
end)
