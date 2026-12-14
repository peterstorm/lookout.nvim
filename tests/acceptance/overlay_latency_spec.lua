-- CT-13: Overlay and refresh latency budgets (NFR-002, NFR-005, SC-009; AD-15, AD-16), end to end through
-- `setup` (lua/lookout/init.lua) in the benchmark world (tests/support/bench.lua): src/big.lua, 2,000 lines,
-- touched by PRs #1..#5 in five separate regions, among 200 open PRs served as two undelayed index pages
-- by the stand-in gh.
--
-- Each budget is the p95 of 20 samples after 3 warm-ups (bench.measure): a sample runs from vim.uv.hrtime()
-- just before the dispatch (nvim_exec_autocmds or nvim_cmd) to the User autocmd fired after drawing, its
-- wait (vim.wait) capped at twice the budget plus any subtracted pause (the edit remap waits up to
-- 2 * 30 + 150 ms of wall time), and a testcase stops at its second over-budget sample. A
-- breach fails with the p95 and every sample. A sample ends only on an event after which the five
-- touching PRs' labels and exact marks are on screen where they belong, so a fast but wrong draw is no
-- sample; anything else a sample got wrong is collected and fails the testcase after the budget.
--
--   * cached entry: leave the file for a scratch buffer and come back; PR data and hunks stay cached;
--   * hunk-cache miss: a restarted editor (memory caches gone, AD-15's restart) refreshes the index while
--     another file is visible, then enters src/big.lua, whose hunks were never computed;
--   * edit remap: one unsaved edit (a line added at the top, then removed), then a dispatched
--     TextChanged; the configured 150 ms debounce (config.debounce_ms, its default) is subtracted;
--   * index refresh: a restarted editor in a fresh copy of the world whose first refresh saw no open PR,
--     then `:Review refresh` sees all 200, every head a changed head (as CT-15 measured its share), to
--     LookoutRefreshed.
--
-- The world looks like GitHub as CT-2's does: origin reads git@github.com:lookout/bench.git everywhere
-- (raw or insteadOf-expanded) and a core.sshCommand beside the repository serves the bare origin.

local world = require("support.world")
local gh = require("support.gh")
local bench = require("support.bench")
local ow = require("acceptance.support.overlay_world")

local SLUG = "lookout/bench"
local REMOTE_URL = ("git@github.com:%s.git"):format(SLUG)
local NOW = 1765497600 -- 2025-12-12T00:00:00Z, after every benchmark PR's updatedAt; fixed, so no TTL expires
local VIEWER = "octocat" -- authors no benchmark PR: every mark is "open"
local EDIT_PAUSE_MS = 150 -- config.debounce_ms's default (FR-009)
local PAUSE_SLACK_MS = 10 -- a libuv timer counts from the loop's cached clock, so it may end a few ms early
local SWITCH_MS = 20 -- a buffer switch's untimed pause, as between a user's keystrokes
local OTHER = "src/mod01.lua" -- touched by the 25-file PR #5 only
local FIRST_WAIT_MS = 3 * world.WAIT_MS -- a first refresh fetches all 200 heads (CT-15: within 1.8 s)

-- Loading lookout -------------------------------------------------------------------------------------------------

---lookout's entry point (lua/lookout/init.lua); while it does not exist the testcase fails as not implemented.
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

---Calls the real setup with the default config; answers a recorder of lookout's User events from now on.
---@return lookout.test.OverlayEvents
local function setup()
  lookout().setup({})
  return ow.record_events()
end

---A Neovim restart as far as lookout can tell (memory caches gone, disk kept), then setup again.
---@return lookout.test.OverlayEvents
local function restart()
  world.restart()
  return setup()
end

-- Triggers: Neovim's own dispatchers and loop ---------------------------------------------------------------------

---@param event string
---@param bufnr integer
local function autocmd(event, bufnr)
  vim.api.nvim_exec_autocmds(event, { buffer = bufnr, modeline = false })
end

local function review_refresh()
  vim.api.nvim_cmd({ cmd = "Review", args = { "refresh" } }, {})
end

---Runs the event loop until `pred` holds, or fails naming `what` and what `detail` shows then.
---@param what string
---@param pred fun(): boolean
---@param ms integer?
---@param detail (fun(): any)?
local function wait_until(what, pred, ms, detail)
  if not vim.wait(ms or world.WAIT_MS, pred, 5) then
    error(("timed out waiting for %s%s"):format(what, detail and ("; now: " .. vim.inspect(detail())) or ""), 2)
  end
end

---Runs the event loop for `ms` with nothing to wait for.
---@param ms integer
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 5)
end

---Shows `bufnr` in the current window without running autocmds (the specs dispatch them).
---@param bufnr integer
local function show(bufnr)
  vim.cmd("noautocmd buffer " .. bufnr)
end

-- Pure: what the benchmark PRs put on screen ----------------------------------------------------------------------

---@class BenchRegion
---@field line integer  the region's first line on main (where its label goes)
---@field label string

---The five touching PRs' regions of src/big.lua on main: each starts at the first line its head changes.
---@param model lookout.bench.Model
---@return BenchRegion[]
local function regions(model)
  local base = vim.split(model.base[bench.BIG], "\n", { plain = true })
  local out = {}
  for _, n in ipairs(bench.TOUCHING) do
    local pr = model.prs[n]
    local file = vim.iter(pr.files):find(function(f)
      return f.path == bench.BIG
    end)
    local head = vim.split(file.content, "\n", { plain = true })
    local first = 1
    while base[first] == head[first] do
      first = first + 1
    end
    out[#out + 1] = { line = first, label = ("#%d %s · %s"):format(n, pr.author, pr.title) }
  end
  return out
end

---The labels the regions show with `offset` lines added above them.
---@param rs BenchRegion[]
---@param offset integer
---@return table<integer, string[]>
local function expected_labels(rs, offset)
  local out = {}
  for _, r in ipairs(rs) do
    out[r.line + offset] = { r.label }
  end
  return out
end

-- Shell: what is on screen ----------------------------------------------------------------------------------------

---True when exactly the regions' labels are drawn, `offset` lines down, each on an exact open mark.
---@param bufnr integer
---@param rs BenchRegion[]
---@param offset integer
---@return boolean
local function on_screen(bufnr, rs, offset)
  if not vim.deep_equal(expected_labels(rs, offset), ow.labels(bufnr)) then
    return false
  end
  local marks = ow.marks(bufnr)
  for _, r in ipairs(rs) do
    if not vim.tbl_contains(marks[r.line + offset] or {}, "exact:open") then
      return false
    end
  end
  return true
end

---The sampler's `match`: a LookoutOverlayChanged for `bufnr` after which the regions are on screen,
---`offset` lines down (a constant, or read at each event when the case's edits move the regions).
---@param bufnr integer
---@param rs BenchRegion[]
---@param offset integer|fun(): integer
---@return fun(ev: table): boolean
local function drawn(bufnr, rs, offset)
  return function(ev)
    local at = type(offset) == "function" and offset() or offset --[[@as integer]]
    return type(ev.data) == "table" and ev.data.bufnr == bufnr and on_screen(bufnr, rs, at)
  end
end

-- Shell: the benchmark world --------------------------------------------------------------------------------------

---Makes origin read as GitHub (CT-2's way): a core.sshCommand beside the repository runs the real
---`git upload-pack` on the bare origin for every fetch.
---@param r lookout.test.Repo
local function as_github(r)
  local ssh = r.root .. "/github-ssh"
  local fd = assert(io.open(ssh, "wb"))
  fd:write(table.concat({
    "#!/bin/sh",
    "# Stand-in ssh for " .. REMOTE_URL .. ": serves the bare origin beside this script.",
    ("exec %s upload-pack \"$(dirname \"$0\")/origin.git\""):format(vim.fn.shellescape(vim.env.LOOKOUT_REAL_GIT)),
    "",
  }, "\n"))
  fd:close()
  assert(vim.uv.fs_chmod(ssh, 493)) -- 0755
  r:query({ "config", "core.sshCommand", ssh })
  r:query({ "config", "ssh.variant", "simple" })
  r:query({ "remote", "set-url", "origin", REMOTE_URL })
end

---bench.lua's index node in CT-2's shape (tests/fixtures/graphql/overlay/index.json): not the viewer's,
---each file with its GitHub changeType.
local function index_node(_, node)
  local files = vim.deepcopy(node.files)
  for _, f in ipairs(files.nodes) do
    f.changeType = f.deletions == 0 and "ADDED" or "MODIFIED"
  end
  return vim.tbl_extend("force", node, { viewerDidAuthor = false, files = files })
end

local NO_OPEN_PRS = {
  data = { repository = { pullRequests = { totalCount = 0, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = {} } } },
}

---Points the stand-in gh at the 200-PR index (two pages) and the viewer. `first_empty`: the first
---first-page query answers no open PR.
---@param w lookout.bench.World
---@param first_empty boolean?
local function serve(w, first_empty)
  local responses = bench.gh_responses(w, { index_op = ow.OP.index, slug = SLUG, node = index_node })
  if first_empty then
    table.insert(responses[ow.OP.index], 1, { stdout = NO_OPEN_PRS, when = { after = vim.NIL } })
  end
  responses[ow.OP.viewer] = { stdout = { data = { viewer = { login = VIEWER } } }, repeats = true }
  gh.scenario({ responses = responses })
end

---@class BenchCase
---@field w lookout.bench.World
---@field regions BenchRegion[]
---@field buf integer  src/big.lua, current, entered by no autocmd yet

---A fresh copy of the benchmark world as GitHub, served, the clock fixed, src/big.lua open.
---@param first_empty boolean?
---@return BenchCase
local function bench_case(first_empty)
  local w = bench.world()
  as_github(w.repo)
  serve(w, first_empty)
  world.set_time(NOW)
  vim.cmd("noautocmd cd " .. vim.fn.fnameescape(w.repo.dir))
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(w.repo:path(bench.BIG)))
  return { w = w, regions = regions(w.model), buf = vim.api.nvim_get_current_buf() }
end

---Enters src/big.lua the first time: the first refresh and the first draw.
---@param t BenchCase
local function first_draw(t)
  autocmd("BufEnter", t.buf)
  wait_until("the five touching PRs' marks", function()
    return on_screen(t.buf, t.regions, 0)
  end, FIRST_WAIT_MS, function()
    return ow.view(t.buf)
  end)
end

-- Budgets (AD-16) -------------------------------------------------------------------------------------------------

---Measures one budget, then fails with the p95 and every sample on a breach, or with whatever the
---samples got wrong.
---@param spec lookout.bench.Spec
---@param wrong string[]
local function assert_within(spec, wrong)
  local result = bench.measure(spec)
  bench.assert_budget(result)
  eq({}, wrong, spec.label .. ": every sample answered correctly")
  return result
end

-- Testcases -------------------------------------------------------------------------------------------------------

describe("CT-13 overlay latency (AD-16)", function()
  it("FR-001: NFR-002 marks within 50 ms of BufEnter, PR data and hunks cached", function()
    lookout() -- first: fails fast, before any world is built
    local t = bench_case()
    setup()
    first_draw(t)
    local scratch = vim.api.nvim_create_buf(false, true)
    local wrong = {}
    assert_within({
      label = "BufEnter, PR data and hunks cached",
      budget_ms = 50,
      event = "LookoutOverlayChanged",
      match = drawn(t.buf, t.regions, 0),
      before = function()
        autocmd("BufLeave", t.buf)
        show(scratch)
        autocmd("BufEnter", scratch)
        settle(SWITCH_MS)
        autocmd("BufLeave", scratch)
        show(t.buf)
      end,
      dispatch = function()
        autocmd("BufEnter", t.buf)
      end,
    }, wrong)
    eq(2, ow.index_queries(), "PR data stayed cached: the first refresh's two pages, no other")
  end)

  it("FR-001: NFR-002 marks within 300 ms of BufEnter on a hunk-cache miss", function()
    lookout()
    local t = bench_case()
    local other = vim.fn.bufadd(t.w.repo:path(OTHER))
    vim.fn.bufload(other)
    local wrong = {}
    assert_within({
      label = "BufEnter, hunk-cache miss",
      budget_ms = 300,
      event = "LookoutOverlayChanged",
      match = drawn(t.buf, t.regions, 0),
      before = function(i, warmup)
        local events = restart()
        show(other)
        review_refresh()
        autocmd("BufEnter", other)
        local fresh = vim.wait(FIRST_WAIT_MS, function()
          return events.count("LookoutRefreshed") >= 1 and next(ow.marks(other)) ~= nil
        end, 5)
        if not fresh then
          wrong[#wrong + 1] = ("%s %d: no refresh and %s marks before entering %s: %s"):format(warmup and "warm-up" or "sample", i, OTHER, bench.BIG, vim.inspect(ow.view(other)))
        end
        autocmd("BufLeave", other)
        show(t.buf)
        settle(SWITCH_MS)
      end,
      dispatch = function()
        autocmd("BufEnter", t.buf)
      end,
    }, wrong)
  end)

  it("FR-009: NFR-002 marks within 30 ms after the 150 ms edit pause ends", function()
    lookout()
    local t = bench_case()
    setup()
    first_draw(t)
    local offset = 0
    local wrong = {}
    local result = assert_within({
      label = "TextChanged to LookoutOverlayChanged, minus the 150 ms pause",
      budget_ms = 30,
      subtract_ms = EDIT_PAUSE_MS,
      event = "LookoutOverlayChanged",
      match = drawn(t.buf, t.regions, function()
        return offset
      end),
      before = function()
        if offset == 0 then
          vim.api.nvim_buf_set_lines(t.buf, 0, 0, false, { "-- an unsaved line above every region" })
          offset = 1
        else
          vim.api.nvim_buf_set_lines(t.buf, 0, 1, false, {})
          offset = 0
        end
      end,
      dispatch = function()
        autocmd("TextChanged", t.buf)
      end,
    }, wrong)
    -- Extmarks follow an edit on their own, so an event before the pause would pass as a remap.
    for i, ms in ipairs(result.samples) do
      truthy(ms > -PAUSE_SLACK_MS, ("sample %d ended %.1f ms before the 150 ms pause did: %s"):format(i, -ms, bench.describe(result)))
    end
    eq(2, ow.index_queries(), "an edit refreshes nothing")
  end)

  it("FR-008: NFR-005 a refresh of the index for 200 open PRs finishes within 2 s", function()
    lookout()
    local t ---@type BenchCase
    local wrong = {}
    assert_within({
      label = ":Review refresh of 200 open PRs to LookoutRefreshed",
      budget_ms = 2000,
      event = "LookoutRefreshed",
      before = function(i, warmup)
        t = bench_case(true) -- a fresh clone without PR objects: every head is a changed head
        local events = restart()
        autocmd("BufEnter", t.buf)
        local refreshed = vim.wait(world.WAIT_MS, function()
          return events.count("LookoutRefreshed") >= 1
        end, 5)
        if not refreshed then
          wrong[#wrong + 1] = ("%s %d: no first refresh (no open PR) on BufEnter"):format(warmup and "warm-up" or "sample", i)
        end
      end,
      dispatch = review_refresh,
      after = function(i, warmup)
        local what = ("%s %d"):format(warmup and "warm-up" or "sample", i)
        local shown = vim.wait(world.WAIT_MS, function()
          return on_screen(t.buf, t.regions, 0)
        end, 5)
        if not shown then
          wrong[#wrong + 1] = ("%s: the refresh drew no marks of the five touching PRs: %s"):format(what, vim.inspect(ow.view(t.buf)))
        end
        if ow.index_queries() ~= 3 then
          wrong[#wrong + 1] = ("%s: %d index queries, not the empty one and two pages"):format(what, ow.index_queries())
        end
      end,
    }, wrong)
  end)
end)
