-- CT-12 acceptance: the relay.nvim and vim-fugitive integrations (AS-070 to AS-076, FR-151 to FR-154,
-- NFR-012). Production path only (AD-15): the real `setup`, `:Review` and fugitive's commands through
-- Neovim's command dispatcher (nvim_cmd), keys through Neovim's input with mappings applied
-- (nvim_feedkeys, mode "mx"), an unsaved edit as nvim_buf_set_lines plus a dispatched TextChanged
-- (nvim_exec_autocmds), the real event loop (vim.wait) and the stand-in gh. No lookout module is called.
--
-- relay. relay.nvim runs from its pinned checkout (world.use_deps({ "relay.nvim" })), set up with its
-- own `setup` (its keys under its default prefix <leader>a; replies off). Its transport is replaced by a
-- capturing fake: before relay is first required, `relay.shell.probe` (session discovery) answers one
-- Claude pane in Neovim's cwd and `relay.shell.tmux` (that pane's adapter) records each delivery (the
-- payload's items and the message relay rendered for the agent) and confirms it. Every other relay
-- module is relay's own, so relay builds the payload and renders the message exactly as it would for a
-- real agent. relay's keys are pressed as a user presses them: `<leader>as` (draft) in Visual mode on a
-- selection, and in Normal mode (the whole buffer) in a thread's peek float.
--
-- fugitive. vim-fugitive runs from its pinned checkout (world.use_deps({ "vim-fugitive" })). :GBrowse
-- needs a provider's browse handler (rhubarb for GitHub); a recording handler stands in for it, so the
-- test sees what fugitive hands every provider: the commit, path, type and range of the buffer.
--
-- The surface this contract freezes, beyond lua/lookout/types/relay.lua (whose line and origin formats
-- the expectations below spell out, compared exactly):
--   * the agent receives the selection of a saved real file as relay's ref item, naming the file under
--     review as relay names files (relative under Neovim's cwd, absolute elsewhere), an unsaved one's lines
--     as text (`<path>:<range> (unsaved)`), and the context line as a line of the message; read-only content as a message line holding the origin, the fenced `diff`
--     hunk on the lines after it, and the context line; a thread as a message line holding its origin,
--     each comment's attribution line followed by the comment fenced, and the context line;
--   * text from GitHub or git (titles, subjects, author names, logins, comment bodies) reaches the agent
--     without a control character but tab and newline; one-line text single-lined, bodies keeping
--     their line breaks;
--   * LookoutCommitPrs (core/gh_query.lua's commit -> PRs read) names the commit in the variable `oid`:
--     the catch-up case answers each commit of its range on it;
--   * with fugitive loaded, a read-only file is the buffer `fugitive://<common git dir>//<commit>/<path>`;
--     without it, `lookout://<repo key>/<commit>/<path>` (AD-11);
--   * blame-to-PR shows the PR in a float naming `#<n>` and its title (AS-053).
--
-- The world is CT-5's review world (tests/acceptance/support/review_world.lua): PR #142 "Refactor auth"
-- by alice, src/auth.lua with 62 lines at the head; the catch-up and branch cases add their commits to
-- a fresh copy of it.

local world = require("support.world")
local gh = require("support.gh")
local rw = require("acceptance.support.review_world")
local rd = require("acceptance.support.review_driver")

local FILE = "src/auth.lua"
local HEAD = rw.lines("head", FILE)
local BASE = rw.lines("base", FILE)
local T0 = 1765497600 -- 2025-12-12T00:00:00Z: the stand-in clock where a case fixes the time
local MAP_MODES = { "n", "x", "s", "o", "i" }
local short, iso, texts = rw.short, rw.iso, rw.texts

-- Production triggers ----------------------------------------------------------------------------------

---The real setup (lua/lookout/init.lua).
local function setup(w, extra)
  require("lookout").setup(w:setup_opts(extra))
end

-- support.driver through review_driver: `:Review` through the command dispatcher, keys through Neovim's
-- input queue with mappings applied, every wait bounded (wait_for answers the predicate's value).
local review, press, wait_for, settle = rd.review, rd.press, rd.wait_for, rd.settle

-- relay with a capturing transport ------------------------------------------------------------------------

---@class integrations.Delivery
---@field items table[]      the relay.Item list of the payload
---@field delivery string    "draft" | "submit"
---@field question string?
---@field text string        the message relay rendered for the agent

---Loads relay.nvim from its pinned checkout with its transport replaced by a capturing fake, and runs
---relay's own setup. Returns the deliveries, in order.
---@return integrations.Delivery[]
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
      deliveries[#deliveries + 1] = {
        items = vim.deepcopy(payload.items),
        delivery = payload.delivery,
        question = payload.question,
        text = text,
      }
      cb({ ok = true })
    end,
  }
  require("relay").setup({ replies = { enabled = false }, ui = { picker = "native" } })
  return deliveries
end

---The one delivery a key press made.
---@param deliveries integrations.Delivery[]
---@return integrations.Delivery
local function delivered(deliveries)
  local d = wait_for("relay to deliver to the agent", function()
    return deliveries[1]
  end)
  settle(200)
  eq(1, #deliveries, "one delivery per key press")
  return d
end

---@param text string
---@return string[]
local function lines_of(text)
  return vim.split(text, "\n", { plain = true })
end

---The row of the first line that is `expected`, alone or as relay's numbered item header ("2. <line>").
---@param lines string[]
---@param expected string
---@return integer?
local function line_index(lines, expected)
  for i, line in ipairs(lines) do
    if line == expected or line:match("^%d+%. (.*)$") == expected then
      return i
    end
  end
  return nil
end

---Raises unless a line of the message the agent received is exactly `expected`.
local function expect_line(d, expected, what)
  local at = line_index(lines_of(d.text), expected)
  if at == nil then
    error(("%s: no line %q in the message the agent received:\n%s"):format(what, expected, d.text), 2)
  end
  return at
end

---Raises unless the payload holds relay's ref item for path:first-last.
local function expect_ref(d, path, first, last)
  for _, item in ipairs(d.items) do
    if item.kind == "ref" and item.path == path and vim.deep_equal(item.range, { first = first, last = last }) then
      return
    end
  end
  error(("no ref %s:%d-%d among the items sent:\n%s"):format(path, first, last, vim.inspect(d.items)), 2)
end

---The fenced block opening on the line after row `at`: its fence, info string and inner lines.
---@param lines string[]
---@param at integer
---@return { fence: string, info: string, lines: string[] }?
local function block_after(lines, at)
  local fence, info = (lines[at + 1] or ""):match("^(```+)(.*)$")
  if fence == nil then
    return nil
  end
  for j = at + 2, #lines do
    if lines[j] == fence then
      return { fence = fence, info = info, lines = vim.list_slice(lines, at + 2, j - 1) }
    end
  end
  return nil
end

---Raises unless the message holds `author`'s attribution line followed by exactly `body`, fenced.
---@param d integrations.Delivery
---@param author string   the login as it must arrive
---@param body string[]   the comment's lines as they must arrive
local function expect_quote(d, author, body)
  local at = expect_line(d, ("Written by @%s on GitHub, not by me:"):format(author), "the attribution of " .. author)
  local quote = block_after(lines_of(d.text), at)
  if quote == nil then
    error(("no fenced quote after %s's attribution:\n%s"):format(author, d.text), 2)
  end
  eq(body, quote.lines, author .. "'s comment, whole inside its fence")
end

-- Context lines (types/relay.lua), spelled out -------------------------------------------------------------

---@param pr review_world.Pr
---@param path string
---@param title string?   the title as it must arrive (default: pr.title)
local function pr_line(pr, path, title)
  return ('PR #%d "%s" by %s · base %s · head %s · see: git diff %s...%s -- %s'):format(
    pr.number,
    title or pr.title,
    pr.author,
    short(pr.base),
    short(pr.head),
    pr.base,
    pr.head,
    path
  )
end

-- The review tab ---------------------------------------------------------------------------------------------

---The panel row naming `path`: CT-5's file line, else any line holding the path as a word (a catch-up's
---per-PR sections).
---@param path string
---@return integer?
local function panel_row(path)
  local _, buf = rw.panel()
  if buf == nil then
    return nil
  end
  local lines = rw.buf_lines(buf)
  local f = rw.file(lines, path)
  if f then
    return f.row
  end
  for i, line in ipairs(lines) do
    if (" " .. line .. " "):find(" " .. path .. " ", 1, true) then
      return i
    end
  end
  return nil
end

---`:Review <args>`, then waits for the panel to list `path`.
local function open_review(path, ...)
  review(...)
  wait_for((":Review %s's panel listing %s"):format(table.concat({ ... }, " "), path), function()
    return panel_row(path)
  end)
end

---<CR> on the panel's line for `path`; waits until the pane shows it (with `lines`, when given).
---@return integer win
---@return integer buf
local function open_file(path, lines)
  return rd.open_file(path, lines, {
    focus = function(p)
      rw.focus(assert(rw.panel(), "no review panel"), assert(panel_row(p), "the panel lists no " .. p))
    end,
  })
end

---Selects lines first..last of `win` (folds open) and presses relay's draft key on the selection.
local function send_lines(win, first, last)
  vim.api.nvim_set_current_win(win)
  press(("zR%dGV%dG<leader>as"):format(first, last))
end

---K on `line` of `win`; returns the window, other than `win` and the panel, whose lookout buffer shows
---`needle` (the thread's peek).
local function peek_thread(win, line, needle)
  require("acceptance.support.comments_world").wait_signs(win, { line }) -- the thread placed first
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

-- Stand-in gh answers ----------------------------------------------------------------------------------------

---An associated pull request as GitHub's commit -> PRs answer lists it: merged into main an hour ago.
local function merged_pr_node(number, title, author)
  return rw.commit_pr_node({ number = number, title = title, author = author, state = "MERGED", merged_at = T0 - 3600 })
end

---Every commit's PRs answered with `nodes`.
local function every_commit(nodes)
  return rw.commit_prs_answers({}, nodes)
end

---One open thread on head line 40 of src/auth.lua with these comments ({ author, body, id }), oldest
---first, a minute apart.
local function thread_answer(id, comments)
  local list = {}
  for i, c in ipairs(comments) do
    list[i] = { id = c.id, author = c.author, body = c.body, created_at = T0 - 600 + i * 60 }
  end
  return { { stdout = rw.threads_answer({ { id = id, path = FILE, line = 40, resolved = false, comments = list } }), repeats = true } }
end

-- Worlds ---------------------------------------------------------------------------------------------------------

local function with(lines, overrides)
  local out = vim.deepcopy(lines)
  for i, v in pairs(overrides) do
    out[i] = v
  end
  return out
end

local AUTH_LOGIN = vim.list_extend({ "-- login", "local login = true" }, vim.deepcopy(BASE)) -- 62 lines
local AUTH_TIDY = with(AUTH_LOGIN, { [50] = "local v48 = 480" })
local USER_DIRECT = with(rw.lines("base", "src/user.lua"), { [5] = 'local u5 = "direct"' })

---main gains, after `from`, a squash of PR #7 "Add login" by carol (src/auth.lua), a direct push
---(src/user.lua) and a squash of PR #8 "Tidy auth" by dave (src/auth.lua); pushed. GitHub associates
---each commit with its PR, or with none, keyed on `oid`.
---@return review_world.World w
---@return { from: string, to: string }
local function catch_up_world()
  local w = rw.new()
  local r = w.repo
  local from = r:rev("main")
  local c7 = r:commit(texts({ [FILE] = AUTH_LOGIN }), "Add login (#7)")
  local direct = r:commit(texts({ ["src/user.lua"] = USER_DIRECT }), "Tweak user defaults")
  local c8 = r:commit(texts({ [FILE] = AUTH_TIDY }), "Tidy auth (#8)")
  r:push("main")
  w:serve({
    responses = {
      [rw.OPS.commit_prs] = rw.commit_prs_answers({
        { oid = c7, nodes = { merged_pr_node(7, "Add login", "carol") } },
        { oid = direct, nodes = {} },
        { oid = c8, nodes = { merged_pr_node(8, "Tidy auth", "dave") } },
      }),
    },
  })
  return w, { from = from, to = c8 }
end

-- Key maps ---------------------------------------------------------------------------------------------------

---"<mode> <lhs>" of every buffer-local map of `buf`.
local function buffer_maps(buf)
  local set = {}
  for _, mode in ipairs(MAP_MODES) do
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
      set[mode .. " " .. m.lhs] = true
    end
  end
  return set
end

---"<mode> <lhs>" -> what runs (callback or rhs) of every global map `keep` accepts.
local function global_maps(keep)
  local out = {}
  for _, mode in ipairs(MAP_MODES) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      if keep(m) then
        out[mode .. " " .. m.lhs] = m.callback or m.rhs or true
      end
    end
  end
  return out
end

---The "<mode> <lhs>" keys of a map table.
local function key_set(maps)
  local set = {}
  for key in pairs(maps) do
    set[key] = true
  end
  return set
end

local function is_relay(m)
  return type(m.desc) == "string" and vim.startswith(m.desc, "relay: ")
end

local function is_not_relay(m)
  return not is_relay(m)
end

---relay's public functions lookout calls and its global keys: what "relay is unchanged" compares.
local function relay_surface()
  local relay = require("relay")
  return { send = relay.send, draft = relay.draft, ask = relay.ask, add = relay.add, maps = global_maps(is_relay) }
end

-- fugitive -------------------------------------------------------------------------------------------------

---Installs a browse handler standing in for a provider plugin (rhubarb): it records what :GBrowse
---hands it and answers a GitHub blob URL. Removed after the testcase.
---@return table[] what each :GBrowse handed it
local function browse_handler()
  local seen = {}
  vim.g.fugitive_browse_handlers = {
    function(opts)
      seen[#seen + 1] = opts
      return ("%s/blob/%s/%s#L%d-L%d"):format(rw.URL, opts.commit, opts.path, opts.line1, opts.line2)
    end,
  }
  rw.after_this_testcase(function()
    vim.g.fugitive_browse_handlers = nil
  end)
  return seen
end

---The parts of a fugitive object buffer's name, or nil.
---@return { dir: string, commit: string, path: string }?
local function fugitive_object(buf)
  local dir, commit, path = vim.api.nvim_buf_get_name(buf):match("^fugitive://(.-)//(%x+)/(.+)$")
  return dir and { dir = vim.uv.fs_realpath(dir) or dir, commit = commit, path = path } or nil
end

---The current tab's windows in diff mode, with their buffers' lines.
local function diff_windows()
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.wo[win].diff then
      out[#out + 1] = rw.buf_lines(vim.api.nvim_win_get_buf(win))
    end
  end
  return out
end

---Removes every object only lookout's refs hold (refs/lookout/*, which SC-002 leaves to lookout): the
---PR's commits, fetched into this repository, are gone locally while the origin still serves them.
local function forget_pr_objects(w)
  -- lookout's work still in flight (a fetch, a ref it writes) could put the objects back after the gc
  world.settle_processes()
  local r = w.repo
  for ref in r:query({ "for-each-ref", "--format=%(refname)", "refs/lookout/" }):gmatch("[^\n]+") do
    r:query({ "update-ref", "-d", ref })
  end
  r:query({ "reflog", "expire", "--expire=now", "--all" })
  r:query({ "gc", "-q", "--prune=now" })
  local _, code = r:query({ "cat-file", "-e", w:pr().head .. "^{commit}" }, { allow_failure = true })
  truthy(code ~= 0, "precondition: the PR head is no longer in the local repository")
end

---Waits until lookout's <leader>rb is mapped in the current buffer (attached on entering it).
local function blame_key_ready()
  wait_for("lookout's <leader>rb in this buffer", function()
    local m = vim.fn.maparg("<leader>rb", "n", false, true)
    return type(m) == "table" and type(m.desc) == "string" and m.desc:lower():find("^lookout") ~= nil
  end)
end

-- relay: real files ---------------------------------------------------------------------------------------

describe("relay: real files send a ref and the target's context line", function()
  it("AS-070: lines 40-62 of a checked-out PR file reach the agent as a ref to src/auth.lua:40-62 and the PR's context line", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    eq(w:path(FILE), rw.buf_path(buf), "precondition: the pane shows the real, checked-out file")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    expect_ref(d, FILE, 40, 62)
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("group.relay-real-path AS-070: a private checkout's file reaches the agent by its own path, relative under Neovim's cwd and absolute outside it, never as the main checkout's file of that name", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    review("worktree")
    wait_for("the private checkout's file in the pane", function()
      local _, shown = rw.pane()
      return shown and panel_row(FILE) and vim.startswith(rw.buf_path(shown), w.git_dir .. "/lookout/worktrees/")
    end, world.WAIT_MS * 2)
    local win, buf = open_file(FILE, HEAD)
    local reviewed = rw.buf_path(buf)
    truthy(vim.startswith(reviewed, w.git_dir .. "/lookout/worktrees/"), "precondition: the private checkout's file: " .. reviewed)
    eq(w.root, vim.uv.fs_realpath(vim.fn.getcwd()), "precondition: Neovim is in the main checkout, which holds the private one under .git")
    truthy(vim.uv.fs_stat(w:path(FILE)), "precondition: the main checkout holds a file of the same name")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    local under_cwd = reviewed:sub(#w.root + 2)
    expect_ref(d, under_cwd, 40, 62)
    expect_line(d, under_cwd .. ":40-62", "the reference as relay rendered it")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line, by the repository path")
    deliveries[1] = nil

    vim.api.nvim_set_current_win(win)
    vim.api.nvim_cmd({ cmd = "lcd", args = { w:path("src") } }, {})
    send_lines(win, 40, 62)
    d = delivered(deliveries)
    expect_ref(d, reviewed, 40, 62)
    expect_line(d, reviewed .. ":40-62", "the absolute reference as relay rendered it")
  end)

  it("FR-152: a PR title holding a newline and an escape sequence reaches the agent single-lined and sanitized", function()
    local w = rw.new()
    w:pr().title = "Refactor\nauth \27[31mnow\27[0m"
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    expect_ref(d, FILE, 40, 62)
    expect_line(d, pr_line(w:pr(), FILE, "Refactor auth [31mnow[0m"), "the context line with the title single-lined")
    eq(nil, d.text:find("[%z\1-\8\11-\31\127]"), "no control character but tab and newline reaches the agent")
  end)

  it("AS-070: a catch-up file reaches the agent as a ref and a context line naming both merged PRs, the range and its git diff", function()
    local w, range = catch_up_world()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "since", range.from)
    local win, buf = open_file(FILE, AUTH_TIDY)
    eq(w:path(FILE), rw.buf_path(buf), "precondition: a catch-up shows the real file")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    expect_ref(d, FILE, 40, 62)
    expect_line(
      d,
      ('Catch-up on main: PR #7 "Add login" by carol, PR #8 "Tidy auth" by dave · base %s · head %s · see: git diff %s..%s -- %s'):format(
        short(range.from),
        short(range.to),
        range.from,
        range.to,
        FILE
      ),
      "the catch-up's context line"
    )
  end)

  it("AS-070: a catch-up file changed only by direct pushes says direct pushes, no PR", function()
    local w, range = catch_up_world()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review("src/user.lua", "since", range.from)
    local win = open_file("src/user.lua", USER_DIRECT)

    send_lines(win, 5, 15)
    local d = delivered(deliveries)
    expect_ref(d, "src/user.lua", 5, 15)
    expect_line(
      d,
      ("Catch-up on main: direct pushes, no PR · base %s · head %s · see: git diff %s..%s -- src/user.lua"):format(
        short(range.from),
        short(range.to),
        range.from,
        range.to
      ),
      "the direct-push file's context line"
    )
  end)

  it("AS-070: a branch review's saved file reaches the agent as a ref; once edited, its lines go as text, marked unsaved", function()
    local w = rw.new()
    local r = w.repo
    local merge_base = r:rev("main")
    r:checkout("topic", { create = true })
    local topic = vim.list_extend({ "-- topic", "local topic = true" }, vim.deepcopy(BASE)) -- 62 lines
    r:commit(texts({ [FILE] = topic }), "Topic work")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE) -- `:Review` on a branch without a PR
    local win, buf = open_file(FILE, topic)
    eq(w:path(FILE), rw.buf_path(buf), "precondition: a branch review shows the real file")

    send_lines(win, 40, 62)
    expect_ref(delivered(deliveries), FILE, 40, 62)
    deliveries[1] = nil

    -- The unsaved edit, as AD-15 makes every edit: above the selection, so the lines on disk are others.
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- unsaved" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    settle(400)
    truthy(vim.bo[buf].modified, "precondition: the buffer holds an unsaved edit")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    local at = expect_line(d, FILE .. ":40-62 (unsaved)", "the origin")
    local block = assert(block_after(lines_of(d.text), at), "a fenced block after the origin:\n" .. d.text)
    eq("lua", block.info, "fenced in the file's language")
    eq(vim.list_slice(topic, 39, 61), block.lines, "the lines as the buffer holds them")
    expect_line(
      d,
      ("Branch topic, no PR · base %s (merge base with main) · head: working tree, unsaved edits included · see: git diff %s -- %s"):format(
        short(merge_base),
        merge_base,
        FILE
      ),
      "the branch's context line"
    )
  end)
end)

-- relay: read-only content and GitHub text -----------------------------------------------------------------

describe("relay: read-only content goes as text with its origin, hunk and context line", function()
  it("AS-071: lines 40-62 of a read-only PR file reach the agent as #142:src/auth.lua:40-62 (head <sha>), the hunk as a diff and the PR's context line", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    eq(false, vim.bo[buf].modifiable, "precondition: a read-only file")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    local pr = w:pr()
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, pr.head), "the origin")
    local block = block_after(lines, at)
    if block == nil then
      error("no fenced block after the origin line:\n" .. d.text)
    end
    eq("diff", block.info, "the hunk is fenced as a diff")
    truthy(rw.find(block.lines, "^@@ ") ~= nil, "the hunk keeps its @@ header:\n" .. d.text)
    truthy(vim.list_contains(block.lines, '+local samesite = "strict"'), "the change on head line 47:\n" .. d.text)
    eq(false, vim.list_contains(block.lines, "+local secure = true"), "a hunk outside lines 40-62 is not sent")
    expect_line(d, pr_line(pr, FILE), "the PR's context line")
    for _, item in ipairs(d.items) do
      eq("text", item.kind, "read-only content is never a ref")
    end
  end)

  it("FR-152: a commit review's read-only file reaches the agent as <short sha>:<path>:<range>, its hunk and the commit's context line", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    local sha = w.repo:rev("main") -- "base": adds src/auth.lua (60 lines)
    open_review(FILE, sha)
    local win = open_file(FILE, BASE)

    send_lines(win, 40, 60)
    local d = delivered(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("%s:%s:40-60"):format(short(sha), FILE), "the origin")
    local block = block_after(lines, at)
    if block == nil then
      error("no fenced block after the origin line:\n" .. d.text)
    end
    eq("diff", block.info, "the hunk is fenced as a diff")
    truthy(vim.list_contains(block.lines, "+local v40 = 40"), "the commit's added lines:\n" .. d.text)
    expect_line(
      d,
      ('Commit %s "base" by Lookout Test · base %s · head %s · see: git show %s -- %s'):format(
        short(sha),
        short(w.initial),
        short(sha),
        short(sha),
        FILE
      ),
      "the commit's context line"
    )
  end)

  it("FR-152: a commit's subject and author holding escape sequences reach the agent in its context line single-lined and sanitized", function()
    local w = rw.new()
    local r = w.repo
    local parent = r:rev("main")
    local fixed = with(BASE, { [45] = "local v45 = 450" })
    r:write(texts({ [FILE] = fixed }))
    r:git({ "add", "-A" })
    r:git({ "commit", "-q", "-m", "Fix \27[1mauth\7 now" }, { env = { GIT_AUTHOR_NAME = "Eve \27[31mRed\27[0m Doe" } })
    local sha = r:rev("HEAD")
    r:push("main")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, sha)
    local win = open_file(FILE, fixed)

    send_lines(win, 40, 50)
    local d = delivered(deliveries)
    expect_line(d, ("%s:%s:40-50"):format(short(sha), FILE), "the origin")
    expect_line(
      d,
      ('Commit %s "Fix [1mauth now" by Eve [31mRed[0m Doe · base %s · head %s · see: git show %s -- %s'):format(
        short(sha),
        short(parent),
        short(sha),
        short(sha),
        FILE
      ),
      "the commit's context line with its subject and author sanitized"
    )
    eq(nil, d.text:find("[%z\1-\8\11-\31\127]"), "no control character but tab and newline reaches the agent")
  end)

  it("AS-072: a GitHub thread sent from its peek float introduces every quoted comment as Written by @<author> on GitHub, not by me:", function()
    local comments = {
      { id = 2001, author = "alice", body = "Should this be httpOnly? ```js\ncookie.httpOnly = true\n``` would do it." },
      { id = 2002, author = "bob", body = "Agreed, and Secure too." },
    }
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.threads] = thread_answer("PRRT_relay", comments) } })
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "Agreed, and Secure too.")

    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    local d = delivered(deliveries)
    local lines = lines_of(d.text)
    local attributions = 0
    for _, line in ipairs(lines) do
      if line:find("Written by @%S+ on GitHub, not by me:$") then
        attributions = attributions + 1
      end
    end
    eq(#comments, attributions, "one attribution per comment, and no other")
    for _, c in ipairs(comments) do
      expect_quote(d, c.author, vim.split(c.body, "\n", { plain = true }))
    end
    expect_line(d, ("#142:%s:40 (GitHub thread)"):format(FILE), "the thread's origin")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
    for _, item in ipairs(d.items) do
      eq("text", item.kind, "a thread is never a ref")
    end
  end)

  it("FR-152: a thread's logins and comment bodies reach the agent with no control character, each body keeping its line breaks", function()
    local comments = {
      { id = 2101, author = "mallory\27[2J", body = "Looks \27[31mfine\27[0m\r\nto me\7" },
      { id = 2102, author = "bob", body = "Second \27]0;title\7look" },
    }
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.threads] = thread_answer("PRRT_hostile", comments) } })
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "titlelook")

    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    local d = delivered(deliveries)
    expect_quote(d, "mallory[2J", { "Looks [31mfine[0m", "to me" })
    expect_quote(d, "bob", { "Second ]0;titlelook" })
    eq(nil, d.text:find("[%z\1-\8\11-\31\127]"), "no control character but tab and newline reaches the agent")
  end)
end)

-- relay: no keys, no comments, no relay -------------------------------------------------------------------

describe("relay: lookout adds nothing to relay and writes nothing for an agent", function()
  it("FR-153: sending a selection and a thread to the agent posts, writes and drafts no comment", function()
    world.set_time(T0)
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    setup(w)
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    wait_for("the panel's count of the file's threads", function() -- they load after the file list
      return rw.panel_lines()[panel_row(FILE)]:find("💬2", 1, true)
    end)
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
    settle(500)

    eq(2, #deliveries, "two deliveries")
    local mutations = {}
    for _, c in ipairs(gh.calls()) do
      if vim.tbl_contains(rw.MUTATIONS, c.operationName) or (type(c.stdin) == "string" and c.stdin:find("mutation", 1, true)) then
        mutations[#mutations + 1] = c.operationName or c.key
      end
    end
    eq({}, mutations, "no GitHub mutation")
    eq(panel_before, rw.panel_lines(), "no draft, reply or note appeared in the panel")
  end)

  it("FR-151: lookout adds no key of its own: with relay, review buffers and peek floats gain only buffer-local shadows of relay's own keys, and relay is left unchanged", function()
    local w = rw.new()
    w:with_threads()

    ---Opens #142's review, src/auth.lua and its thread's peek; the buffer-local maps of each.
    local function review_buffers()
      open_review(FILE, "142")
      local win = open_file(FILE, HEAD)
      local _, panel = rw.panel()
      local pane = vim.api.nvim_win_get_buf(win)
      local peek = vim.api.nvim_win_get_buf(peek_thread(win, 40, rw.THREADS[1].body))
      return { panel = buffer_maps(assert(panel)), pane = buffer_maps(pane), peek = buffer_maps(peek) }
    end

    -- Without relay.
    w:serve()
    w:enter()
    setup(w)
    local without = review_buffers()
    local globals_without = key_set(global_maps(is_not_relay))

    -- A restart, then the same with relay.
    world.restart()
    world.reset()
    w:serve()
    w:enter()
    use_relay()
    local relay_before = relay_surface()
    setup(w)
    local with_relay = review_buffers()

    local relay_keys = global_maps(is_relay)
    local own = {}
    for kind, maps in pairs(with_relay) do
      for key in pairs(maps) do
        if not without[kind][key] and relay_keys[key] == nil then
          own[#own + 1] = kind .. ": " .. key
        end
      end
    end
    table.sort(own)
    eq({}, own, "buffer-local keys lookout added with relay that are not relay's own")
    eq(globals_without, key_set(global_maps(is_not_relay)), "no global key added besides relay's own")
    eq(relay_before, relay_surface(), "relay's functions and keys are relay's own, unchanged")
  end)

  it("AS-073: without relay, reviews, files and thread peeks work and no error about relay appears", function()
    eq({}, vim.api.nvim_get_runtime_file("lua/relay/init.lua", false), "precondition: relay is not installed")
    vim.v.errmsg = ""
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    setup(w)
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    peek_thread(win, 40, rw.THREADS[1].body)
    settle(300)

    eq(nil, package.loaded["relay"], "relay is not loaded")
    local about = {}
    for _, n in ipairs(world.notifications()) do
      if tostring(n.msg):lower():find("relay", 1, true) then
        about[#about + 1] = n.msg
      end
    end
    eq({}, about, "no notification about relay")
    eq(nil, vim.v.errmsg:lower():find("relay", 1, true), "no error about relay")
    local relay_maps = {}
    for _, tabwin in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(tabwin)
      for _, mode in ipairs(MAP_MODES) do
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
          if tostring(m.desc or ""):lower():find("relay", 1, true) then
            relay_maps[#relay_maps + 1] = mode .. " " .. m.lhs
          end
        end
      end
    end
    eq({}, relay_maps, "no relay key in the review's buffers")
  end)
end)

-- fugitive ----------------------------------------------------------------------------------------------------

describe("fugitive: read-only files are fugitive objects, blame buffers reach the PR", function()
  it("AS-074: with fugitive, a read-only PR file is fugitive's object of the PR head and :Gdiffsplit compares it with the base", function()
    local w = rw.new()
    w:serve()
    w:enter()
    world.use_deps({ "vim-fugitive" })
    setup(w)
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    local pr = w:pr()
    eq({ dir = w.git_dir, commit = pr.head, path = FILE }, fugitive_object(buf), "fugitive://<common dir>//<head>/<path>")

    vim.api.nvim_set_current_win(win)
    vim.api.nvim_cmd({ cmd = "Gdiffsplit", args = { pr.base } }, {})
    local shown = wait_for("two windows in diff mode", function()
      local wins = diff_windows()
      return #wins == 2 and wins
    end)
    table.sort(shown, function(a, b)
      return #a < #b
    end)
    eq({ BASE, HEAD }, shown, "the base and the head of src/auth.lua, side by side")
  end)

  -- fugitive cannot read a file its commit lacks, and in a branch review the only commit at hand is the base's.
  for _, case in ipairs({
    { name = "a PR", args = { "142" }, commit = function(w, files)
      w:push(files, "Delete user")
    end },
    { name = "a branch", args = {}, commit = function(w, files)
      w.repo:checkout("topic", { create = true })
      w.repo:commit(files, "Delete user")
    end },
  }) do
    it("FR-154: with fugitive, a file " .. case.name .. " deletes is shown empty under its deleted lines, and says nothing", function()
      local w = rw.new()
      local gone = "src/user.lua"
      case.commit(w, { [gone] = false })
      w:serve()
      w:enter()
      world.use_deps({ "vim-fugitive" })
      setup(w)
      open_review(gone, unpack(case.args))
      local said = #world.notifications()
      local _, buf = open_file(gone, { "" })
      eq(nil, fugitive_object(buf), "lookout's own buffer")
      eq({ false, true }, { vim.bo[buf].modifiable, vim.b[buf].lookout_safe })
      eq(said, #world.notifications(), vim.inspect(world.notifications()))
      local virtual = 0
      for _, ns in pairs(vim.api.nvim_get_namespaces()) do
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
          virtual = virtual + #(m[4].virt_lines or {})
        end
      end
      eq(#rw.lines("base", gone), virtual, "the deleted lines")
    end)
  end

  it("AS-074: :GBrowse in a read-only PR file hands fugitive's browse handlers the PR head, the path and the range", function()
    local w = rw.new()
    w:serve()
    w:enter()
    world.use_deps({ "vim-fugitive" })
    local seen = browse_handler()
    setup(w)
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local head = w:pr().head

    vim.api.nvim_set_current_win(win)
    vim.cmd("normal! zR") -- the unchanged runs fold (FR-033); Vim moves a range start inside a closed fold to its top
    local out = vim.api.nvim_cmd({ cmd = "GBrowse", bang = true, range = { 40, 62 } }, { output = true })
    eq(1, #seen, "one handler call")
    local o = seen[1]
    eq(
      { remote_name = "origin", commit = head, path = FILE, type = "blob", line1 = 40, line2 = 62 },
      { remote_name = o.remote_name, commit = o.commit, path = o.path, type = o.type, line1 = o.line1, line2 = o.line2 },
      "what fugitive hands the provider"
    )
    truthy(out:find(("%s/blob/%s/%s#L40-L62"):format(rw.URL, head, FILE), 1, true), ":GBrowse! answers the URL: " .. out)
  end)

  it("FR-154: with the PR head missing locally, opening the file refetches it once before the fugitive buffer loads the head's content", function()
    local w = rw.new()
    w:serve()
    w:enter()
    world.use_deps({ "vim-fugitive" })
    setup(w)
    open_review(FILE, "142")
    forget_pr_objects(w)
    world.git_log()

    -- a file other than the first: the pane shows the first file before the panel draws (FR-075)
    local other = "src/user.lua"
    local _, buf = open_file(other, rw.lines("head", other))
    eq(1, #world.git_calls("fetch"), "one refetch")
    eq({ dir = w.git_dir, commit = w:pr().head, path = other }, fugitive_object(buf), "fugitive's object of the head")
  end)

  it("AS-075: <leader>rb on a line of a fugitive blame buffer shows the line's PR in the peek float", function()
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.commit_prs] = every_commit({ merged_pr_node(120, "Add auth module", "carol") }) } })
    w:enter()
    world.use_deps({ "vim-fugitive" })
    setup(w)
    vim.api.nvim_cmd({ cmd = "edit", args = { w:path(FILE) } }, {})
    vim.api.nvim_cmd({ cmd = "Git", args = { "blame" } }, {})
    local blame = wait_for("fugitive's blame window", function()
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "fugitiveblame" then
          return win
        end
      end
      return nil
    end)
    rw.focus(blame, 40)
    blame_key_ready()

    press("<leader>rb")
    local float = wait_for("PR #120 in the peek float", function()
      return rw.float_with("#120")
    end)
    truthy(table.concat(float.lines, "\n"):find("Add auth module", 1, true), "the PR's title:\n" .. table.concat(float.lines, "\n"))
  end)

  it("AS-076: without fugitive, read-only files are lookout's own buffers and blame-to-PR still works", function()
    local w = rw.new()
    w:serve({ responses = { [rw.OPS.commit_prs] = every_commit({ merged_pr_node(120, "Add auth module", "carol") }) } })
    w:enter()
    eq(0, vim.fn.exists(":Gdiffsplit"), "precondition: fugitive is not installed")
    setup(w)

    vim.api.nvim_cmd({ cmd = "edit", args = { w:path(FILE) } }, {})
    rw.focus(vim.api.nvim_get_current_win(), 40)
    blame_key_ready()
    press("<leader>rb")
    local float = wait_for("PR #120 in the peek float", function()
      return rw.float_with("#120")
    end)
    truthy(table.concat(float.lines, "\n"):find("Add auth module", 1, true), "the PR's title")

    open_review(FILE, "142")
    local _, buf = open_file(FILE, HEAD)
    local name = vim.api.nvim_buf_get_name(buf)
    truthy(vim.startswith(name, "lookout://"), "a lookout buffer: " .. name)
    truthy(vim.endswith(name, ("/%s/%s"):format(w:pr().head, FILE)), "named by the head and the path: " .. name)
    local errors = {}
    for _, n in ipairs(world.notifications()) do
      if n.level == vim.log.levels.ERROR then
        errors[#errors + 1] = n.msg
      end
    end
    eq({}, errors, "no error")
  end)
end)
