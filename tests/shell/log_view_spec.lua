-- shell/log_view: `:Lookout log` (AD-12, FR-100) over real windows. The view shows core/log's entries and
-- the Session's log notes (shell/ports LogPort.notes), merged oldest first, in a float lookout made
-- through safe_buf, with the keys `config.view_keys(cfg, "log")` returns.
-- world's after-each cleanup unloads lookout and closes every window, so each testcase requires the
-- module afresh.

local world = require("support.world")

---@return table
local function log_view()
  return require("lookout.shell.log_view")
end

---A parsed Config over `opts`.
---@param opts table?
---@return lookout.Config
local function config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

local AT = 1765400000

---@param n integer
---@param over table?
---@return lookout.LogEntry
local function entry(n, over)
  local e = {
    at = AT + n,
    op = "git.show",
    argv_summary = "git show abc" .. n,
    ms = 10 * n,
    timeout_ms = 10000,
    outcome = "ok",
  }
  for k, v in pairs(over or {}) do
    e[k] = v
  end
  return e
end

---@param at integer
---@return string
local function stamp(at)
  return os.date("%Y-%m-%d %H:%M:%S", at) --[[@as string]]
end

---@param win integer
---@return string
local function title_of(win)
  local title = vim.api.nvim_win_get_config(win).title
  if type(title) == "table" then
    return vim.trim(table.concat(vim.tbl_map(function(c)
      return c[1]
    end, title)))
  end
  return vim.trim(title or "")
end

---The log floats open now.
---@return integer[]
local function log_wins()
  return vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= "" and title_of(w) == "lookout log"
  end, vim.api.nvim_list_wins())
end

---The buffer-local lookout normal-mode map for `lhs` in `buf`, or nil.
---@param buf integer
---@param lhs string
---@return table?
local function lookout_map(buf, lhs)
  local want = vim.api.nvim_replace_termcodes(lhs, true, true, true)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    local raw = m.lhsraw or vim.api.nvim_replace_termcodes(m.lhs, true, true, true)
    if raw == want and type(m.desc) == "string" and m.desc:find("^lookout") then
      return m
    end
  end
  return nil
end

---@param lhs string
local function press(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
end

---Closes every float `body` leaves open, failed or not.
---@param body fun()
---@return fun()
local function tidy(body)
  return function()
    local ok, e = xpcall(body, debug.traceback)
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
    if not ok then
      error(e, 0)
    end
  end
end

describe("log_view.open", function()
  it("opens a float titled lookout log with the cursor in it, in a safe read-only buffer", tidy(function()
    local view = log_view().open({ entry(1) }, config(), {})
    eq({ view.win }, log_wins())
    eq(view.win, vim.api.nvim_get_current_win(), "the cursor is in the log")
    eq(view.bufnr, vim.api.nvim_win_get_buf(view.win))
    eq(true, vim.b[view.bufnr].lookout_safe)
    eq(false, vim.bo[view.bufnr].modeline)
    eq(false, vim.bo[view.bufnr].modifiable)
    eq("nofile", vim.bo[view.bufnr].buftype)
  end))

  it("shows one line per run, oldest first, with when, outcome, duration against its timeout, op and argv", tidy(function()
    local es = {
      entry(1),
      entry(2, { op = "gh.index", argv_summary = "gh api graphql", outcome = "failed", error_kind = "gh_failed", ms = 812, timeout_ms = 15000 }),
      entry(3, { op = "git.fetch", argv_summary = "git fetch origin", outcome = "timed_out", error_kind = "fetch_failed", ms = 30000, timeout_ms = 30000 }),
    }
    local view = log_view().open(es, config(), {})
    -- The outcome column is as wide as its widest label (22), each duration right-aligned to the widest (5).
    eq({
      stamp(AT + 1) .. "  ok" .. (" "):rep(20) .. "     10 ms / 10000 ms  git.show  git show abc1",
      stamp(AT + 2) .. "  failed gh_failed" .. (" "):rep(6) .. "    812 ms / 15000 ms  gh.index  gh api graphql",
      stamp(AT + 3) .. "  timed_out fetch_failed  30000 ms / 30000 ms  git.fetch  git fetch origin",
    }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
    eq(3, vim.api.nvim_win_get_cursor(view.win)[1], "the cursor on the newest run")
  end))

  it("says so when no run is logged yet", tidy(function()
    local view = log_view().open({}, config(), {})
    eq({ "no git or gh run logged yet" }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
  end))

  it("refuses a call without its notes list and opens nothing: a caller with no notes passes {}", tidy(function()
    local ok, err = pcall(log_view().open, { entry(1) }, config())
    eq(false, ok, "a missing notes list is a caller bug, not an empty log")
    truthy(tostring(err):find("notes", 1, true), "the error names the notes list: " .. tostring(err))
    eq({}, log_wins(), "no log float opened")
  end))

  it("FR-100: lists the log's notes among the runs by time, oldest first, a note after a run of its second", tidy(function()
    local view = log_view().open({ entry(1), entry(3) }, config(), {
      { at = AT, line = "gh index dropped pr 9: number is not a count" },
      { at = AT + 1, line = "store /c/pr-7.json dropped drafts lookout-bad-draft: commit is not a SHA" },
    })
    eq({
      stamp(AT) .. "  gh index dropped pr 9: number is not a count",
      stamp(AT + 1) .. "  ok  10 ms / 10000 ms  git.show  git show abc1",
      stamp(AT + 1) .. "  store /c/pr-7.json dropped drafts lookout-bad-draft: commit is not a SHA",
      stamp(AT + 3) .. "  ok  30 ms / 10000 ms  git.show  git show abc3",
    }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
    eq(4, vim.api.nvim_win_get_cursor(view.win)[1], "the cursor on the newest row")
  end))

  it("FR-100: shows the notes alone when no run is logged, and strips control characters from them", tidy(function()
    local view = log_view().open({}, config(), { { at = AT, line = "store x dropped\27[2J\nnotes n1" } })
    eq({ stamp(AT) .. "  store x dropped[2J notes n1" }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
  end))

  it("strips control characters from what it shows", tidy(function()
    local view = log_view().open({ entry(1, { argv_summary = "git show \27[2J\nx\194\155y", op = "git.show\r" }) }, config(), {})
    local line = vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false)[1]
    eq(stamp(AT + 1) .. "  ok  10 ms / 10000 ms  git.show  git show [2J xy", line)
  end))

  it("strips control characters from an error kind and pads the outcome column to the clean label", tidy(function()
    local es = {
      entry(1),
      entry(2, { outcome = "failed", error_kind = "gh_failed\27[31m\n", ms = 5 }),
    }
    local view = log_view().open(es, config(), {})
    -- The cleaned label "failed gh_failed[31m" (20) sets the outcome column; durations take 2 columns.
    eq({
      stamp(AT + 1) .. "  ok" .. (" "):rep(18) .. "  10 ms / 10000 ms  git.show  git show abc1",
      stamp(AT + 2) .. "  failed gh_failed[31m   5 ms / 10000 ms  git.show  git show abc2",
    }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
  end))

  it("closes on q, a buffer-local lookout map", tidy(function()
    local view = log_view().open({ entry(1) }, config(), {})
    truthy(lookout_map(view.bufnr, "q"), "q is mapped with a lookout desc")
    press("q")
    eq({}, log_wins())
    eq(false, vim.api.nvim_buf_is_valid(view.bufnr), "the buffer is wiped with its window")
  end))

  it("binds keys.views.log.close instead of q when remapped", tidy(function()
    local view = log_view().open({ entry(1) }, config({ keys = { views = { log = { close = "<leader>vq" } } } }), {})
    eq(nil, lookout_map(view.bufnr, "q"), "q is not mapped")
    truthy(lookout_map(view.bufnr, "<leader>vq"), "the new lhs is mapped")
    press("<leader>vq")
    eq({}, log_wins())
  end))

  it("binds no close key when keys.views.log.close is false", tidy(function()
    local view = log_view().open({ entry(1) }, config({ keys = { views = { log = { close = false } } } }), {})
    eq({}, vim.tbl_filter(function(m)
      return type(m.desc) == "string" and m.desc:find("^lookout") ~= nil
    end, vim.api.nvim_buf_get_keymap(view.bufnr, "n")))
  end))

  it("replaces the log already open: one log float at a time, showing the latest entries", tidy(function()
    local lv = log_view()
    local first = lv.open({ entry(1) }, config(), {})
    local second = lv.open({ entry(1), entry(2) }, config(), {})
    eq(false, vim.api.nvim_win_is_valid(first.win), "the first log closed")
    eq({ second.win }, log_wins())
    eq(2, #vim.api.nvim_buf_get_lines(second.bufnr, 0, -1, false))
  end))

  it("leaves the cursor in the window it came from when the log closes", tidy(function()
    local from = vim.api.nvim_get_current_win()
    log_view().open({ entry(1) }, config(), {})
    press("q")
    eq(from, vim.api.nvim_get_current_win())
    eq(0, #world.notifications(), "nothing notified")
  end))
end)
