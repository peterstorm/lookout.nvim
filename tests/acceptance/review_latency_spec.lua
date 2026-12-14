-- CT-14 acceptance: the review tab's latency budgets (FR-030, FR-033; NFR-005, SC-009; AD-16).
--
-- Production path only (AD-15): the real `setup` (lua/lookout/init.lua), `:Review <n>` through Neovim's
-- command dispatcher, the real event loop through vim.wait, real git against the benchmark world
-- (tests/support/bench.lua) and the undelayed stand-in gh on PATH. No lookout port is faked.
--
-- The benchmark PR is bench.WIDE_PR (#5): 25 files, src/big.lua (2,000 lines on main) first in path
-- order, then src/mod01.lua .. src/mod24.lua. Each sample dispatches `:Review 5` and is timed by
-- bench.lua's sampler from vim.uv.hrtime() just before the dispatch to the User `LookoutReviewChanged`
-- autocmd: `what = "panel"`, or `what = "file"` (the review shows its first file without a key, per the
-- plan's Data Flow `panel.render → tab → open file → inline.render → file_pane`). Untimed after each
-- sample, the testcase waits for both events, checks what the tab shows and closes it with
-- `:Review close`. Per budget: 3 warm-ups, then 20 samples, p95 by nearest rank, each sample capped at
-- twice its budget, the measurement stopped at the second over-budget sample; a breach fails with the
-- p95 and every sample.
--
-- Before the samples one untimed `:Review refresh` runs to its `LookoutRefreshed`, capped at twice
-- CT-13's 2 s index-refresh budget (AD-16's cap for that budget), so the index is cached and every PR
-- head is already at its OID: the budgets exclude the network (NFR-005) and fetching (AD-16).
--
-- Call shapes this file depends on, as CT-5 (support/review_world.lua) declares them: the open-PR index
-- is GraphQL operation "LookoutOpenPrs" (page cursor `after`), the PR detail "LookoutPrDetail" (variable
-- `number`) in tests/fixtures/graphql/review/pr_detail.json's shape, threads "LookoutReviewThreads";
-- the panel's first line is `#<n> <title>` and its file lines `  <mark> <change> <path>`; the file pane
-- is the tab's rightmost window, holding the head's lines inline (deleted lines are virtual, FR-033).
-- Each sample also checks the first file's inline diff marks as CT-5's AS-025 reads them (rw.virt_lines,
-- rw.line_highlighted "DiffAdd", rw.foldclosed): src/big.lua's one hunk replaces 10 lines and inserts 3,
-- so its 10 base lines are virtual above the hunk, the 3 inserted lines are added and line 1 is folded.

local world = require("support.world")
local bench = require("support.bench")
local rw = require("acceptance.support.review_world")

local SLUG = "lookout/bench"
local URL = "https://github.com/" .. SLUG
local PANEL_BUDGET_MS = 500
local FILE_BUDGET_MS = 1000
local REFRESH_CAP_MS = 2 * 2000 -- AD-16's cap on CT-13's index-refresh budget
local EVENT = "LookoutReviewChanged"
local GROUP = "review_latency_spec"

-- Loading lookout ------------------------------------------------------------------------------------

---The production entry point; a module that does not exist yet fails the testcase as not implemented.
local function lookout()
  local ok, mod = pcall(require, "lookout")
  if ok then
    return mod
  end
  if tostring(mod):find("module 'lookout' not found", 1, true) then
    error("not implemented: lookout (lua/lookout/init.lua)", 0)
  end
  error(mod, 0)
end

-- The benchmark world as GitHub --------------------------------------------------------------------------

---Makes the working repository's origin read as GitHub while fetching from the bench's bare origin.
---@param r lookout.test.Repo
local function as_github(r)
  local remote = URL .. ".git"
  r:query({ "config", "remote.origin.url", remote })
  r:query({ "config", ("url.%s.insteadOf"):format(r.origin), remote })
end

---bench.lua's index node in CT-5's index shape: open, not the viewer's, each file with its changeType.
local function index_node(_, node)
  local files = vim.deepcopy(node.files)
  for _, f in ipairs(files.nodes) do
    f.changeType = f.deletions == 0 and "ADDED" or "MODIFIED"
  end
  return vim.tbl_extend("force", node, {
    state = "OPEN",
    viewerDidAuthor = false,
    reviewRequests = { nodes = {} },
    files = files,
  })
end

---A benchmark PR's detail in pr_detail.json's shape: review_world's builder over bench's values.
---@param pr lookout.bench.Pr
local function pr_detail(pr)
  local body = rw.detail_body({
    number = pr.number,
    title = pr.title,
    body = "",
    author = pr.author,
    head_ref = pr.head_ref,
    base_ref = "main",
    head = pr.head_oid,
    base = pr.base_oid,
    checks = "SUCCESS",
    state = "OPEN",
    is_draft = false,
    viewer_did_author = false,
    updated_at = 0,
  })
  local node = body.data.repository.pullRequest
  node.url = ("%s/pull/%d"):format(URL, pr.number)
  node.updatedAt = pr.updated_at
  return body
end

---Points the stand-in gh at the bench's index and every PR's detail, with no threads, the viewer and no
---commit PRs; every answer undelayed and repeating.
---@param w lookout.bench.World
local function serve(w)
  local no_threads = { totalCount = 0, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = {} }
  bench.scenario(w, {
    index_op = rw.OPS.index,
    detail_op = rw.OPS.detail,
    number_var = rw.NUMBER_VAR,
    slug = SLUG,
    node = index_node,
    detail = pr_detail,
  }, {
    [rw.OPS.threads] = {
      { stdout = { data = { repository = { pullRequest = { reviewThreads = no_threads } } } }, repeats = true },
    },
    [rw.OPS.viewer] = { { stdout = { data = { viewer = { login = rw.VIEWER } } }, repeats = true } },
    ["user"] = { { stdout = { login = rw.VIEWER }, repeats = true } },
    [rw.OPS.commit_prs] = {
      { stdout = { data = { repository = { object = { associatedPullRequests = { nodes = {} } } } } }, repeats = true },
    },
  })
end

-- Driving the editor ----------------------------------------------------------------------------------

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---The benchmark world served as GitHub, cwd = its working tree (a user starting Neovim there), the real
---setup, then one untimed refresh so the index is cached and every head is at its OID.
---@return lookout.bench.World
local function start()
  local L = lookout()
  local w = bench.world()
  local root = assert(vim.uv.fs_realpath(w.repo.dir))
  as_github(w.repo)
  serve(w)
  vim.fn.chdir(root)
  L.setup({ repos = { [root] = SLUG } })
  local refreshed = false
  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup(GROUP, { clear = true }),
    pattern = "LookoutRefreshed",
    once = true,
    callback = function()
      refreshed = true
    end,
  })
  review("refresh")
  if not vim.wait(REFRESH_CAP_MS, function()
    return refreshed
  end, 10) then
    error(("the priming :Review refresh fired no LookoutRefreshed within %d ms"):format(REFRESH_CAP_MS), 0)
  end
  return w
end

---Records every `LookoutReviewChanged` `what` since the last reset.
local function event_log()
  local log = { whats = {} }
  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup(GROUP, { clear = false }),
    pattern = EVENT,
    callback = function(ev)
      log.whats[#log.whats + 1] = type(ev.data) == "table" and ev.data.what or vim.NIL
    end,
  })
  function log.reset()
    log.whats = {}
  end
  function log.seen(what)
    return vim.tbl_contains(log.whats, what)
  end
  return log
end

---A file's content as lines, without the empty string after the final newline.
---@param content string
---@return string[]
local function lines_of(content)
  local lines = vim.split(content, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

---The inline diff of a file whose base and head differ in one hunk (FR-033): the base lines between the
---common prefix and suffix are deleted, drawn as virtual lines above the hunk's first head line; the head
---lines past the ones that replace them are added; the unchanged run before the hunk is folded. The
---probes are the head lines checked: line 1 (unchanged, so neither added nor folded open) against both,
---the inserted lines for `added` (how a replacing line is highlighted is CT-5's to say, not this
---file's), and every hunk line for `folded`.
---@param base string
---@param head string
---@return { probes: { added: integer[], folded: integer[] }, want: table }
local function inline_expectation(base, head)
  local b, h = lines_of(base), lines_of(head)
  local p = 0
  while p < #b and p < #h and b[p + 1] == h[p + 1] do
    p = p + 1
  end
  local q = 0
  while q < #b - p and q < #h - p and b[#b - q] == h[#h - q] do
    q = q + 1
  end
  local deleted = vim.list_slice(b, p + 1, #b - q)
  local added, probes = {}, { added = { 1 }, folded = { 1 } }
  for row = p + 1, #h - q do
    probes.folded[#probes.folded + 1] = row
    if row > p + #deleted then
      added[#added + 1] = row
      probes.added[#probes.added + 1] = row
    end
  end
  return {
    probes = probes,
    want = { deleted = { { at = p + 1, lines = deleted } }, added = added, folded = { 1 } },
  }
end

---What a correct review of the benchmark PR shows: its header, its paths in order, and its first file
---(the 2,000-line src/big.lua) in the pane with the head's line count and its inline diff marks.
---@param model lookout.bench.Model
---@param pr lookout.bench.Pr
---@return { probes: { added: integer[], folded: integer[] }, view: table }
local function expected_view(model, pr)
  local content = {}
  for _, f in ipairs(pr.files) do
    content[f.path] = f.content
  end
  local paths = vim.tbl_keys(content)
  table.sort(paths)
  local first = paths[1]
  local inline = inline_expectation(model.base[first], content[first])
  return {
    probes = inline.probes,
    view = {
      header = ("#%d %s"):format(pr.number, pr.title),
      paths = paths,
      first = first,
      first_lines = #lines_of(content[first]),
      inline = inline.want,
    },
  }
end

---The file pane's inline diff marks in inline_expectation's terms, read as CT-5's AS-025 reads them:
---lookout's virtual lines by the head line they sit above (runs above one line merged, trailing padding
---trimmed), and which probe lines are highlighted as added and which sit in a closed fold.
---@param win integer
---@param buf integer
---@param probes { added: integer[], folded: integer[] }
local function inline_marks(win, buf, probes)
  local deleted = {}
  for _, v in ipairs(rw.virt_lines(buf)) do
    local at = v.above and v.row + 1 or v.row + 2
    local texts = vim.tbl_map(function(s)
      return (s:gsub("%s+$", ""))
    end, v.lines)
    local last = deleted[#deleted]
    if last ~= nil and last.at == at then
      vim.list_extend(last.lines, texts)
    else
      deleted[#deleted + 1] = { at = at, lines = texts }
    end
  end
  local added, folded = {}, {}
  for _, row in ipairs(probes.added) do
    if rw.line_highlighted(buf, row, "DiffAdd") then
      added[#added + 1] = row
    end
  end
  for _, row in ipairs(probes.folded) do
    if rw.foldclosed(win, row) ~= -1 then
      folded[#folded + 1] = row
    end
  end
  return { deleted = deleted, added = added, folded = folded }
end

---What the current tab shows, in expected_view's terms; absent parts are nil.
---@param probes { added: integer[], folded: integer[] }
local function current_view(probes)
  if rw.panel() == nil then
    return {}
  end
  local lines = rw.panel_lines()
  local view = { header = lines[1], paths = rw.paths(lines) }
  local win, buf = rw.pane()
  if buf ~= nil then
    view.first = vim.api.nvim_buf_get_name(buf):match("([^/]+/[^/]+)$")
    view.first_lines = vim.api.nvim_buf_line_count(buf)
    view.inline = inline_marks(win, buf, probes)
  end
  return view
end

---The sampler spec for `:Review <n>` on the benchmark PR timed to the event `what`. Untimed after each
---sample: wait for the panel and file events, record into `wrong` anything the tab shows wrongly, close
---the tab with `:Review close` and wait until only the user's tab is left.
---@param model lookout.bench.Model
---@param what "panel"|"file"
---@param budget_ms number
---@param wrong string[]
---@return lookout.bench.Spec
local function review_sample(model, what, budget_ms, wrong)
  local pr = model.prs[bench.WIDE_PR]
  local log = event_log()
  local expected = expected_view(model, pr)
  local want = expected.view
  local function note(i, warmup, msg)
    wrong[#wrong + 1] = ("%s %d: %s"):format(warmup and "warm-up" or "sample", i, msg)
  end
  return {
    label = (":Review %d to %s %q"):format(pr.number, EVENT, what),
    budget_ms = budget_ms,
    event = EVENT,
    match = function(ev)
      return type(ev.data) == "table" and ev.data.what == what
    end,
    before = log.reset,
    dispatch = function()
      review(tostring(pr.number))
    end,
    after = function(i, warmup)
      if not vim.wait(world.WAIT_MS, function()
        return log.seen("panel") and log.seen("file")
      end, 10) then
        note(i, warmup, ("events seen %s, want panel and file"):format(vim.inspect(log.whats)))
      end
      local got = current_view(expected.probes)
      if not vim.deep_equal(want, got) then
        note(i, warmup, ("the tab shows %s, want %s"):format(vim.inspect(got), vim.inspect(want)))
      end
      if rw.panel() ~= nil then
        review("close")
      end
      if not vim.wait(world.WAIT_MS, function()
        return #vim.api.nvim_list_tabpages() == 1
      end, 10) then
        note(i, warmup, ("%d tabs left after :Review close"):format(#vim.api.nvim_list_tabpages()))
        pcall(vim.cmd, "silent! tabonly!")
      end
    end,
  }
end

---Measures one budget; every sample must also have opened the benchmark PR's review and closed it.
---Either failure names the p95 (or the early stop) and every sample.
---@param spec lookout.bench.Spec
---@param wrong string[]
local function assert_within(spec, wrong)
  local result = bench.measure(spec)
  eq({}, wrong, bench.describe(result) .. "; every sample opens the benchmark PR's review and closes it")
  bench.assert_budget(result)
end

describe("CT-14 review tab latency budgets (AD-16)", function()
  it("FR-030: NFR-005 the panel is visible within 500 ms of :Review", function()
    local w = start()
    local wrong = {}
    assert_within(review_sample(w.model, "panel", PANEL_BUDGET_MS, wrong), wrong)
  end)

  it("FR-033: NFR-005 the first file diff is shown within 1 s of :Review", function()
    local w = start()
    local wrong = {}
    assert_within(review_sample(w.model, "file", FILE_BUDGET_MS, wrong), wrong)
  end)
end)
