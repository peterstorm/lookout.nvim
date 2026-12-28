-- CT-2: the overlay, through the production path (AD-15). Each testcase requires lookout first (a missing
-- module fails it before any world is built), builds a copy of the overlay world (a temp repository
-- whose bare origin carries the PR heads; tests/acceptance/support/overlay_world.lua), points the stand-in
-- gh at a scenario, calls setup, triggers through Neovim's own dispatchers (nvim_exec_autocmds,
-- nvim_feedkeys in mode "mx", nvim_cmd) and runs the event loop with vim.wait. It observes only what a
-- user or a statusline can: the signs and labels in lookout's namespaces, overlay_status(), the User
-- events, the captured vim.notify, and the stand-in gh's and git shim's call logs.
--
-- Also decided here (named next to their anchors): NFR-001 (overlay dispatch never blocks), NFR-003 and
-- SC-006 (one refresh for many triggers), NFR-004 (BufEnter refreshes at most once per TTL), NFR-006
-- (left buffers are never drawn), SC-007 (failure keeps the marks, shows staleness, notifies once).

local world = require("support.world")
local gh = require("support.gh")
local ow = require("acceptance.support.overlay_world")

local AUTH, OTHER, THIRD, OLD_NAME = ow.AUTH, ow.OTHER, ow.THIRD, ow.OLD_NAME
local DELAY_MS = 1000 -- what the NFR-001 cases delay gh and git by, each
local DELAYED_WAIT_MS = 2 * DELAY_MS + world.WAIT_MS
local LIMITS = require("support.budget").nfr001(DELAY_MS)

-- Triggers: Neovim's own dispatchers ---------------------------------------------------------------------------

-- support.driver: autocommands, keys as typed (mappings applied), `:Review` through the command
-- dispatcher, bounded waits answering the predicate's value (a timeout shows `detail()`, when given).
local driver = require("support.driver")
local autocmd, keys, review, wait_until, settle = driver.fire, driver.press, driver.review, driver.wait_for, driver.settle

local wait_marks = ow.wait_marks

-- The world ---------------------------------------------------------------------------------------------------

---Opens a repository file in the current window without running autocmds: the specs dispatch them.
---@param r lookout.test.Repo
---@param path string
---@return integer bufnr
local function open(r, path)
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(r:path(path)))
  return vim.api.nvim_get_current_buf()
end

---@class OverlayCase
---@field lookout table
---@field repo lookout.test.Repo
---@field buf integer
---@field events lookout.test.OverlayEvents

---@param opts { index: lookout.test.OverlayAnswer[], file: string?, config: table?, before: fun(r: lookout.test.Repo)?, edit: fun(bufnr: integer)? }
---@return OverlayCase
local function start(opts)
  local lookout = require("lookout") -- first: fails fast, before any world is built
  local r = ow.repo()
  if opts.before then
    opts.before(r)
  end
  ow.scenario(opts.index)
  world.git_log()
  world.set_time(ow.T0)
  vim.cmd("noautocmd cd " .. vim.fn.fnameescape(r.dir))
  local events = ow.record_events()
  local buf = open(r, opts.file or AUTH)
  if opts.edit then
    opts.edit(buf)
  end
  lookout.setup(opts.config or {})
  return { lookout = lookout, repo = r, buf = buf, events = events }
end

---Leaves the current buffer and enters a repository file, as a user switching buffers does.
---@param t OverlayCase
---@param path string
---@return integer bufnr
local function switch_to(t, path)
  autocmd("BufLeave", vim.api.nvim_get_current_buf())
  local buf = open(t.repo, path)
  autocmd("BufEnter", buf)
  return buf
end

---The PR number the peek float shows: the first "#n" of its title, else of its lines.
local function peeked_pr()
  local f = ow.floats()[1]
  if not f then
    return nil
  end
  local n = f.title:match("#(%d+)")
  for _, line in ipairs(f.lines) do
    n = n or line:match("#(%d+)")
  end
  return tonumber(n)
end

---A 10 ms repeating timer; `stop()` answers the largest gap between ticks in ms (NFR-001).
local function tick_monitor()
  local ticks = {}
  local timer = assert(vim.uv.new_timer())
  timer:start(0, 10, function()
    ticks[#ticks + 1] = vim.uv.hrtime() / 1e6
  end)
  return {
    stop = function()
      timer:stop()
      timer:close()
      local gap = 0
      for i = 2, #ticks do
        gap = math.max(gap, ticks[i] - ticks[i - 1])
      end
      return gap, #ticks
    end,
  }
end

---Milliseconds one dispatch call took to return.
local function timed(fn)
  local t0 = vim.uv.hrtime()
  fn()
  return (vim.uv.hrtime() - t0) / 1e6
end

-- On screen ------------------------------------------------------------------------------------------------------

describe("overlay on screen", function()
  it("AS-001: an open PR's changed lines carry the exact mark in its state's color, and only its first line the label", function()
    local t = start({ index = { { prs = { 142 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    eq({ [40] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)

  it("AS-002: lines rewritten by a local commit get the nearby mark on the replacement lines", function()
    local t = start({
      index = { { prs = { 142 } } },
      before = function(r)
        local lines = ow.base_lines(AUTH)
        table.remove(lines, 41)
        table.remove(lines, 40)
        table.insert(lines, 40, "local rewritten_c = true")
        table.insert(lines, 40, "local rewritten_b = true")
        table.insert(lines, 40, "local rewritten_a = true")
        r:commit({ [AUTH] = table.concat(lines, "\n") .. "\n" }, "rewrite auth locally")
      end,
    })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "nearby:open" }, [41] = { "nearby:open" }, [42] = { "nearby:open" } })
    eq({ [40] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)

  it("AS-002: lines rewritten by an unsaved edit below inserted lines get the nearby mark on the replacement lines, never the stale ones", function()
    local t = start({ index = { { prs = { 142 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    vim.api.nvim_buf_set_lines(t.buf, 0, 0, false, { "-- inserted one", "-- inserted two" })
    vim.api.nvim_buf_set_lines(t.buf, 41, 43, false, { "local unsaved_a = 1", "local unsaved_b = 2", "local unsaved_c = 3" })
    autocmd("TextChanged", t.buf)
    wait_marks(t.buf, { [42] = { "nearby:open" }, [43] = { "nearby:open" }, [44] = { "nearby:open" } })
    eq({ [42] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)

  it("AS-003: a PR that only adds lines after line 63 marks line 63 as an insert, labelled with the added line count", function()
    local t = start({ index = { { prs = { 160 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [63] = { "insert:open" } })
    eq({ [63] = { "#160 adds 12 lines" } }, ow.labels(t.buf))
  end)

  it("AS-004: two PRs changing line 41 give one label naming one of them followed by +1, and the peek cycles through both", function()
    local t = start({ index = { { prs = { 170, 171 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [41] = { "exact:open", "exact:open" } })
    local labels = ow.labels(t.buf)
    eq({ 41 }, vim.tbl_keys(labels))
    eq(1, #labels[41], "one label on line 41")
    local named = labels[41][1]:match("^#(%d+) .+ %+1$")
    truthy(named == "170" or named == "171", "label names #170 or #171 then +1: " .. labels[41][1])

    vim.api.nvim_win_set_cursor(0, { 41, 0 })
    keys("<leader>rp")
    local first = wait_until("the peek float", peeked_pr, nil, ow.floats)
    keys("<Tab>")
    local second = wait_until("the peek to show the other PR", function()
      local n = peeked_pr()
      return n ~= first and n
    end, nil, ow.floats)
    local shown = { first, second }
    table.sort(shown)
    eq({ 170, 171 }, shown)
  end)

  it("AS-005: on the branch of open PR #142, only #151 appears in a file both change", function()
    local t = start({
      index = { { prs = { 142, 151 } } },
      before = function(r)
        r:checkout("feature/auth")
      end,
    })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [50] = { "exact:open" } })
    settle(200)
    eq({ [50] = { "exact:open" } }, ow.marks(t.buf), "#142 excluded")
    eq({ [50] = { "#151 bob · tidy auth" } }, ow.labels(t.buf))
  end)

  it("AS-005: two worktrees in one Neovim each leave out their own branch's PR, whichever was entered first", function()
    local t = start({ index = { { prs = { 142, 151 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } })
    local wt = t.repo:add_worktree("wt", "main")
    wt:checkout("feature/auth")
    autocmd("BufLeave", t.buf)
    vim.cmd("noautocmd cd " .. vim.fn.fnameescape(wt.dir))
    local buf = open(wt, AUTH)
    autocmd("BufEnter", buf)
    wait_marks(buf, { [50] = { "exact:open" } })
    settle(200)
    eq({ [50] = { "exact:open" } }, ow.marks(buf), "#142 excluded in the worktree on its branch")
  end)

  it("AS-006: 150 ms after the last edit the marks are recomputed once against the unsaved text, with no git or gh call", function()
    local t = start({ index = { { prs = { 142 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    settle(200)
    local gh_calls, git_calls = #gh.calls(), #world.git_calls()
    local changed = t.events.count("LookoutOverlayChanged", t.buf)
    local last_edit
    for i = 1, 3 do
      vim.api.nvim_buf_set_lines(t.buf, 0, 0, false, { "-- typed " .. i })
      autocmd("TextChanged", t.buf)
      last_edit = vim.uv.hrtime() / 1e6
      settle(50)
    end
    wait_until("one LookoutOverlayChanged after the pause", function()
      return t.events.count("LookoutOverlayChanged", t.buf) > changed
    end)
    settle(300)
    eq(changed + 1, t.events.count("LookoutOverlayChanged", t.buf), "one recompute per pause")
    local fired = t.events.last("LookoutOverlayChanged", t.buf).at_ms
    truthy(fired - last_edit >= 140, ("recomputed %.0f ms after the last edit, before the 150 ms pause ended"):format(fired - last_edit))
    eq({ [43] = { "exact:open" }, [44] = { "exact:open" } }, ow.marks(t.buf))
    eq({ [43] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
    eq(gh_calls, #gh.calls(), "no gh call for an edit")
    eq(git_calls, #world.git_calls(), "no git call for an edit")
  end)

  it("AS-007: a draft PR's marks are drawn in the draft style, dimmer than a ready PR's, when drafts are included (the default)", function()
    local t = start({ index = { { prs = { 142, 180 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [10] = { "exact:draft" }, [40] = { "exact:open" }, [41] = { "exact:open" } })
    eq({ [10] = { "#180 frank · wip cache" }, [40] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)

  it("AS-007: with drafts excluded, a draft PR's marks do not appear", function()
    local t = start({ index = { { prs = { 142, 180 } } }, config = { include_drafts = false } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    settle(200)
    eq({ [40] = { "exact:open" }, [41] = { "exact:open" } }, ow.marks(t.buf))
    eq({ [40] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)

  it("AS-008: a PR that renamed the file I view, from my copy's old path, shows its changes on my file", function()
    local t = start({ index = { { prs = { 200 } } }, file = OLD_NAME })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [5] = { "exact:open" } })
    eq({ [5] = { "#200 grace · rename util" } }, ow.labels(t.buf))
  end)

  it("AS-010: with 3 open PRs touching the file, the statusline reads ⎇ 3 PRs", function()
    local t = start({ index = { { prs = { 142, 151, 160 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } })
    eq("⎇ 3 PRs", t.lookout.overlay_status())
  end)

  it("FR-001: marks are mapped onto the lines in the buffer, unsaved edits made before entering included", function()
    local t = start({
      index = { { prs = { 142 } } },
      edit = function(buf)
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- unsaved one", "-- unsaved two", "-- unsaved three" })
      end,
    })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [43] = { "exact:open" }, [44] = { "exact:open" } })
    eq({ [43] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)

  it("FR-003: marks are colored by PR state, open, draft and mine, each kind with three distinct highlight definitions", function()
    local t = start({ index = { { prs = { 142, 180, 190 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [10] = { "exact:draft" }, [20] = { "exact:mine" }, [40] = { "exact:open" }, [41] = { "exact:open" } })
    for _, kind in ipairs({ "Exact", "Nearby", "Insert" }) do
      local hl = ow.style_highlights(kind)
      for style, def in pairs(hl) do
        truthy(next(def) ~= nil, ("LookoutOverlay%s%s is defined"):format(kind, style:gsub("^%l", string.upper)))
      end
      truthy(not vim.deep_equal(hl.open, hl.draft), kind .. ": draft differs from open")
      truthy(not vim.deep_equal(hl.open, hl.mine), kind .. ": mine differs from open")
      truthy(not vim.deep_equal(hl.draft, hl.mine), kind .. ": mine differs from draft")
    end
  end)

  it("FR-004: each region of a PR carries one label, on the region's first line", function()
    local t = start({ index = { { prs = { 145 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [30] = { "exact:open" }, [70] = { "exact:open" }, [71] = { "exact:open" }, [72] = { "exact:open" } })
    eq({ [30] = { "#145 alice · split change" }, [70] = { "#145 alice · split change" } }, ow.labels(t.buf))
  end)

  it("FR-006: the PR whose branch is checked out stays excluded with local commits on top of it", function()
    local t = start({
      index = { { prs = { 142, 151 } } },
      before = function(r)
        r:checkout("feature/auth")
        r:commit({ ["NOTES.md"] = "local work on the PR branch\n" }, "local work")
      end,
    })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [50] = { "exact:open" } })
    settle(200)
    eq({ [50] = { "exact:open" } }, ow.marks(t.buf))
  end)

  it("FR-007: draft PRs count by default and, with include_drafts = false, neither draw nor count", function()
    local t = start({ index = { { prs = { 142, 151, 180 } } }, config = { include_drafts = false } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } })
    eq("⎇ 2 PRs", t.lookout.overlay_status())
  end)

  it("FR-010: above max_prs the most recently updated open PRs are kept, without a notification", function()
    -- #160 (23:00) is the oldest of #160, #142 (23:50) and #151 (23:55); the index lists it first
    local t = start({ index = { { prs = { 160, 142, 151 }, total = 3 } }, config = { max_prs = 2 } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } })
    settle(200)
    eq({ [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } }, ow.marks(t.buf))
    eq("⎇ 2 PRs", t.lookout.overlay_status())
    eq({}, world.notifications())
  end)
end)

-- The virtual-text toggle ------------------------------------------------------------------------------------------

describe("overlay labels toggle", function()
  it("AS-009: <leader>rv hides the labels and keeps the gutter marks; pressed again it shows them", function()
    local t = start({ index = { { prs = { 142, 151 } } } })
    autocmd("BufEnter", t.buf)
    local marks = { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } }
    wait_marks(t.buf, marks)
    local labels = { [40] = { "#142 alice · refactor auth" }, [50] = { "#151 bob · tidy auth" } }
    eq(labels, ow.labels(t.buf))
    keys("<leader>rv")
    ow.wait_labels(t.buf, {})
    eq(marks, ow.marks(t.buf))
    keys("<leader>rv")
    ow.wait_labels(t.buf, labels)
    eq(marks, ow.marks(t.buf))
  end)

  it("FR-005: a remapped toggle (<leader>xv) toggles the labels only, and <leader>rv is no longer mapped", function()
    local t = start({ index = { { prs = { 142 } } }, config = { keys = { toggle_virt_text = "<leader>xv" } } })
    autocmd("BufEnter", t.buf)
    local marks = { [40] = { "exact:open" }, [41] = { "exact:open" } }
    wait_marks(t.buf, marks)
    eq("", vim.fn.maparg("<leader>rv", "n"), "<leader>rv is unmapped")
    keys("<leader>xv")
    ow.wait_labels(t.buf, {})
    eq(marks, ow.marks(t.buf))
  end)

  it("FR-005: with toggle_virt_text = false the toggle is unmapped and the labels stay", function()
    local t = start({ index = { { prs = { 142 } } }, config = { keys = { toggle_virt_text = false } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    eq("", vim.fn.maparg("<leader>rv", "n"), "<leader>rv is unmapped")
    eq({ [40] = { "#142 alice · refactor auth" } }, ow.labels(t.buf))
  end)
end)

-- Triggers ------------------------------------------------------------------------------------------------------------

describe("overlay refresh and recompute triggers", function()
  it("FR-008: FocusGained, BufEnter past the TTL and :Review refresh each refresh; NFR-004 BufEnter inside the TTL does not", function()
    local t = start({ index = { { prs = { 142 } } }, config = { ttl_s = 120 } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    eq(1, ow.index_queries())

    world.set_time(ow.T0 + 60)
    autocmd("BufEnter", t.buf)
    settle(300)
    eq(1, ow.index_queries(), "BufEnter inside the TTL")

    world.set_time(ow.T0 + 200)
    autocmd("BufEnter", t.buf)
    wait_until("a refresh on BufEnter past the TTL", function()
      return ow.index_queries() == 2
    end)
    wait_until("that refresh to land (a trigger during a running refresh joins it, AS-018)", function()
      return t.events.count("LookoutRefreshed") >= 2
    end)
    autocmd("FocusGained")
    wait_until("a refresh on FocusGained", function()
      return ow.index_queries() == 3
    end)
    wait_until("that refresh to land", function()
      return t.events.count("LookoutRefreshed") >= 3
    end)
    review("refresh")
    wait_until("a refresh on :Review refresh", function()
      return ow.index_queries() == 4
    end)
    wait_until("LookoutRefreshed after each refresh", function()
      return t.events.count("LookoutRefreshed") >= 4
    end)
    eq({ [40] = { "exact:open" }, [41] = { "exact:open" } }, ow.marks(t.buf))
  end)

  it("AS-018: triggers during a running refresh join it: SC-006 and NFR-003, one index query for four triggers", function()
    local t = start({ index = { { prs = { 142 }, delay_ms = 600 } } })
    autocmd("FocusGained")
    autocmd("BufEnter", t.buf)
    review("refresh")
    autocmd("FocusGained")
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    settle(300)
    eq(1, ow.index_queries())
  end)

  it("FR-009: after a refresh the visible buffer's marks are recomputed without entering it again", function()
    local t = start({ index = { { prs = { 142 } }, { prs = { 142, 151 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    review("refresh")
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } })
    eq(2, ow.index_queries())
  end)

  it("FR-009: TextChangedI recomputes the marks once, 150 ms after the last edit", function()
    local t = start({ index = { { prs = { 142 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    settle(200)
    local changed = t.events.count("LookoutOverlayChanged", t.buf)
    vim.api.nvim_buf_set_lines(t.buf, 0, 0, false, { "-- typed in insert mode" })
    autocmd("TextChangedI", t.buf)
    local edited = vim.uv.hrtime() / 1e6
    wait_marks(t.buf, { [41] = { "exact:open" }, [42] = { "exact:open" } })
    settle(300)
    eq(changed + 1, t.events.count("LookoutOverlayChanged", t.buf), "one recompute per pause")
    local fired = t.events.last("LookoutOverlayChanged", t.buf).at_ms
    truthy(fired - edited >= 140, ("recomputed %.0f ms after the edit, before the 150 ms pause ended"):format(fired - edited))
  end)

  it("FR-008: NFR-001 FocusGained, BufEnter and :Review refresh return within 50 ms and never block the loop over 100 ms while gh and git are slow", function()
    world.slow_git({ diff = DELAY_MS })
    local t = start({ index = { { prs = { 142 }, delay_ms = DELAY_MS } } })
    local took = {
      FocusGained = timed(function()
        autocmd("FocusGained")
      end),
      BufEnter = timed(function()
        autocmd("BufEnter", t.buf)
      end),
      ["Review refresh"] = timed(function()
        review("refresh")
      end),
    }
    local monitor = tick_monitor()
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } }, DELAYED_WAIT_MS)
    local gap, ticks = monitor.stop()
    for what, ms in pairs(took) do
      truthy(ms < LIMITS.return_ms, ("%s returned after %.1f ms"):format(what, ms))
    end
    truthy(ticks > 50, "the timer ran while waiting")
    truthy(gap <= LIMITS.gap_ms, ("the loop was blocked for %.1f ms"):format(gap))
  end)

  it("FR-009: NFR-001 TextChanged and BufEnter return within 50 ms and never block the loop over 100 ms until the marks are redrawn", function()
    local t = start({ index = { { prs = { 142 }, delay_ms = DELAY_MS } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } }, DELAYED_WAIT_MS)
    world.slow_git({ diff = DELAY_MS })
    vim.api.nvim_buf_set_lines(t.buf, 0, 0, false, { "-- typed" })
    local edit_ms = timed(function()
      autocmd("TextChanged", t.buf)
    end)
    local enter_ms = timed(function()
      autocmd("BufEnter", t.buf)
    end)
    local monitor = tick_monitor()
    -- Neovim shifts the extmarks with the inserted line at once, so the marks alone cannot show the remap
    -- landed: keep the loop monitored past the debounce and the slow git diff, then check them.
    settle(DELAY_MS + 500)
    wait_marks(t.buf, { [41] = { "exact:open" }, [42] = { "exact:open" } }, DELAYED_WAIT_MS)
    local gap, ticks = monitor.stop()
    truthy(edit_ms < LIMITS.return_ms, ("TextChanged returned after %.1f ms"):format(edit_ms))
    truthy(enter_ms < LIMITS.return_ms, ("BufEnter returned after %.1f ms"):format(enter_ms))
    truthy(ticks > 10, "the timer ran while waiting")
    truthy(gap <= LIMITS.gap_ms, ("the loop was blocked for %.1f ms"):format(gap))
  end)
end)

-- Failures ----------------------------------------------------------------------------------------------------------

describe("overlay failures", function()
  it("AS-015: a failing refresh 9 minutes after the last good one keeps the marks and the statusline reads ⎇ 3 PRs · stale 9m", function()
    local t = start({ index = { { prs = { 142, 151, 160 } }, { fail = "network" } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } })
    local shown = ow.view(t.buf)
    world.set_time(ow.T0 + 9 * 60)
    autocmd("FocusGained")
    wait_until("the stale status", function()
      return t.lookout.overlay_status() == "⎇ 3 PRs · stale 9m"
    end, nil, t.lookout.overlay_status)
    eq(2, ow.index_queries())
    eq(shown, ow.view(t.buf), "SC-007: the last good marks stay")
    wait_until("one notification", function()
      return #world.notifications() == 1
    end, nil, world.notifications)
  end)

  it("AS-016: a second refresh failing for the same reason adds no notification", function()
    local t = start({ index = { { prs = { 142, 151, 160 } }, { fail = "network" } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } })
    world.set_time(ow.T0 + 5 * 60)
    autocmd("FocusGained")
    wait_until("the first failure's notification", function()
      return #world.notifications() == 1
    end, nil, world.notifications)
    world.set_time(ow.T0 + 6 * 60)
    autocmd("FocusGained")
    wait_until("the second failure", function()
      return ow.index_queries() == 3 and t.lookout.overlay_status() == "⎇ 3 PRs · stale 6m"
    end, nil, t.lookout.overlay_status)
    settle(300)
    eq(1, #world.notifications(), "one notification per error kind per session")
  end)

  it("AS-016: a gh auth failure after a network failure is notified once as its own kind, keeps the marks and is never retried without a trigger", function()
    local t = start({ index = { { prs = { 142, 151, 160 } }, { fail = "network" }, { fail = "auth" } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } })
    local shown = ow.view(t.buf)
    world.set_time(ow.T0 + 5 * 60)
    autocmd("FocusGained")
    wait_until("the network failure's notification", function()
      return #world.notifications() == 1
    end, nil, world.notifications)
    world.set_time(ow.T0 + 6 * 60)
    autocmd("FocusGained")
    wait_until("the auth failure's own notification", function()
      return #world.notifications() == 2
    end, nil, world.notifications)
    local auth = world.notifications()[2].msg
    truthy(auth:find("gh auth login", 1, true), "the second line names the auth failure: " .. auth)
    eq(nil, world.notifications()[1].msg:find("gh auth login", 1, true), "the first line is the network failure's")
    eq("⎇ 3 PRs · stale 6m", t.lookout.overlay_status())
    eq(shown, ow.view(t.buf), "SC-007: the last good marks stay")
    eq(3, ow.index_queries())
    settle(600)
    eq(3, ow.index_queries(), "no retry loop: an auth failure waits for the next trigger")

    world.set_time(ow.T0 + 7 * 60)
    autocmd("FocusGained")
    wait_until("the next trigger's query", function()
      return ow.index_queries() == 4 and t.lookout.overlay_status() == "⎇ 3 PRs · stale 7m"
    end, nil, t.lookout.overlay_status)
    settle(300)
    eq(2, #world.notifications(), "the same auth failure again adds no line")
    eq(shown, ow.view(t.buf), "the marks still stay")
  end)

  it("SC-007: a malformed index answer keeps the marks, shows the data's age and is notified once", function()
    local t = start({ index = { { prs = { 142, 151, 160 } }, { fail = "malformed" } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } })
    local shown = ow.view(t.buf)
    world.set_time(ow.T0 + 4 * 60)
    autocmd("FocusGained")
    wait_until("the stale status", function()
      return t.lookout.overlay_status() == "⎇ 3 PRs · stale 4m"
    end, nil, t.lookout.overlay_status)
    eq(shown, ow.view(t.buf), "a parse failure does not clear the overlay")
    wait_until("one notification", function()
      return #world.notifications() == 1
    end, nil, world.notifications)
    local line = world.notifications()[1].msg
    truthy(line:find("GitHub", 1, true), "a fetch from GitHub failed: " .. line)
    world.set_time(ow.T0 + 5 * 60)
    autocmd("FocusGained")
    wait_until("the second malformed answer", function()
      return ow.index_queries() == 3 and t.lookout.overlay_status() == "⎇ 3 PRs · stale 5m"
    end, nil, t.lookout.overlay_status)
    settle(300)
    eq(1, #world.notifications(), "one notification per error kind per session")
    eq(shown, ow.view(t.buf), "the marks still stay")
  end)

  it("FR-012: the statusline counts touching PRs, and after a failure adds the data's age in whole minutes", function()
    local t = start({ index = { { prs = { 142, 151, 160 } }, { fail = "network" } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } })
    eq("⎇ 3 PRs", t.lookout.overlay_status())
    world.set_time(ow.T0 + 9 * 60 + 59)
    autocmd("FocusGained")
    wait_until("the stale status", function()
      return t.lookout.overlay_status() == "⎇ 3 PRs · stale 9m"
    end, nil, t.lookout.overlay_status)
  end)

  it("FR-072: while rate limited no trigger queries GitHub; background ones stay silent, each :Review refresh says so, and after the reset one refresh queries once", function()
    local reset_at = ow.T0 + 600
    local t = start({ index = { { fail = "rate_limit", reset_at = reset_at }, { prs = { 142 } } } })
    autocmd("BufEnter", t.buf)
    wait_until("the rate-limit notice", function()
      return #world.notifications() == 1
    end, nil, world.notifications)
    eq(1, ow.index_queries())

    world.set_time(ow.T0 + 300) -- past the 120 s TTL, before the reset
    autocmd("FocusGained")
    autocmd("BufEnter", t.buf)
    settle(300)
    eq(1, ow.index_queries(), "no query while the gate is closed")
    eq(1, #world.notifications(), "background triggers add no notification")

    review("refresh")
    wait_until("a line for the first :Review refresh", function()
      return #world.notifications() == 2
    end, nil, world.notifications)
    review("refresh")
    wait_until("a line for the second :Review refresh", function()
      return #world.notifications() == 3
    end, nil, world.notifications)
    settle(200)
    eq(1, ow.index_queries(), ":Review refresh runs no query while gated")

    world.set_time(reset_at + 1)
    review("refresh")
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    settle(200)
    eq(2, ow.index_queries(), "one query after the reset")
  end)

  it("AS-019: a force-pushed PR whose commit is gone is re-downloaded once, then reported as object_missing once, while the other PRs are drawn", function()
    local t = start({ index = { { prs = { 142, 210, 211 } } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [40] = { "exact:open" }, [41] = { "exact:open" } })
    settle(200)
    local lost = ow.lose_head(t.repo, 210)
    local fetched = ow.fetches_naming(lost)

    local other = switch_to(t, OTHER)
    wait_marks(other, { [15] = { "exact:open" } })
    wait_until("the object_missing notice", function()
      return #world.notifications() == 1
    end, nil, world.notifications)
    settle(300)
    eq({ [15] = { "exact:open" } }, ow.marks(other), "#211 drawn, #210 not")
    eq({ [15] = { "#211 ivan · other tweak" } }, ow.labels(other))
    eq(fetched + 1, ow.fetches_naming(lost), "one re-download of the PR")

    local third = switch_to(t, THIRD)
    wait_until("a LookoutOverlayChanged on the third buffer", function()
      return t.events.count("LookoutOverlayChanged", third) > 0
    end)
    settle(300)
    eq({}, ow.marks(third))
    eq(1, #world.notifications(), "object_missing is reported once")
  end)

  it("AS-020: NFR-006 work for a buffer left mid-computation is thrown away, and nothing is drawn into the buffer entered next", function()
    world.slow_git({ diff = 800 })
    local t = start({ index = { { prs = { 142 } } } })
    local auth = t.buf
    autocmd("BufEnter", auth)
    wait_until("the merge base, which the diff comes after", function()
      return #world.git_calls("merge-base") > 0
    end)
    eq(0, #world.git_calls("diff"), "the diff has not ended when the buffer is left")
    local third = switch_to(t, THIRD)
    wait_until("a git diff call", function()
      return #world.git_calls("diff") > 0
    end)
    settle(300)
    eq({}, ow.view(auth).marks, "nothing drawn into the left buffer")
    eq({}, ow.view(auth).labels, "nothing drawn into the left buffer")
    eq({ marks = {}, labels = {} }, ow.view(third), "nothing drawn into the entered buffer")

    world.slow_git(nil)
    autocmd("BufLeave", third)
    vim.cmd("noautocmd buffer " .. auth)
    autocmd("BufEnter", auth)
    wait_marks(auth, { [40] = { "exact:open" }, [41] = { "exact:open" } })
  end)
end)
