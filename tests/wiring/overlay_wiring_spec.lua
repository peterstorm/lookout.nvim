-- wiring/overlay (AD-1): what the overlay's wiring adds over orchestrator/overlay, through the real
-- `setup` in the CT-2 overlay world (tests/acceptance/support/overlay_world.lua). CT-2 decides the overlay
-- itself; these cases decide the wiring's own choices: the User events it fires, a buffer entered again
-- under another directory's repository moving to that repository's Overlay, the line it shows when a
-- peek or a pick has no PR to show (or the picked PR no marked line), the picker's choice opening the
-- peek on that PR, the labels' toggle reaching an overlay built after it, keymaps and highlights across
-- setups and :colorscheme, :Lookout log (the runs and the Session's log notes), each Overlay logging
-- into its own Session's log, the statusline outside a repository file, and the peek's `o`
-- reaching the review "open" handler with the file and line (init.lua's open_review seam).
--
-- Triggers are Neovim's own dispatchers (nvim_exec_autocmds, nvim_feedkeys "mx", nvim_cmd); the loop runs
-- through vim.wait. vim.notify, vim.ui.select and os.time are support.world's stand-ins.

local world = require("support.world")
local ow = require("acceptance.support.overlay_world")

local AUTH = ow.AUTH
local MARKS_142 = { [40] = { "exact:open" }, [41] = { "exact:open" } }
local LABEL_142 = { [40] = { "#142 alice · refactor auth" } }
local REVIEW_WIRING = "lookout.wiring.review"
local OVERLAY_WIRING = "lookout.wiring.overlay"
local HUNK_CACHE = "lookout.orchestrator.hunk_cache"

after_each_check(function()
  package.preload[REVIEW_WIRING] = nil
  if package.preload[HUNK_CACHE] then -- a case stood the HunkCache in: the next loads the real one
    package.preload[HUNK_CACHE] = nil
    package.loaded[HUNK_CACHE], package.loaded[OVERLAY_WIRING] = nil, nil
  end
end)

-- Triggers --------------------------------------------------------------------------------------------------

---@param event string
---@param bufnr integer?
local function autocmd(event, bufnr)
  vim.api.nvim_exec_autocmds(event, bufnr and { buffer = bufnr, modeline = false } or { modeline = false })
end

---@param lhs string
local function keys(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
end

local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---@param what string
---@param pred fun(): any
---@param detail (fun(): any)?
local function wait_until(what, pred, detail)
  local got
  local ok = vim.wait(world.WAIT_MS, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if not ok then
    error(("timed out waiting for %s%s"):format(what, detail and ("; now: " .. vim.inspect(detail())) or ""), 2)
  end
  return got
end

---@param ms integer
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

local function wait_marks(bufnr, marks)
  wait_until("marks " .. vim.inspect(marks), function()
    return vim.deep_equal(marks, ow.marks(bufnr))
  end, function()
    return ow.view(bufnr)
  end)
end

-- The world ----------------------------------------------------------------------------------------------------

---@param r lookout.test.Repo
---@param path string
---@return integer
local function open(r, path)
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(r:path(path)))
  return vim.api.nvim_get_current_buf()
end

local function messages()
  return vim.tbl_map(function(n)
    return n.msg
  end, world.notifications())
end

---@class WiringCase
---@field lookout table
---@field repo lookout.test.Repo
---@field buf integer
---@field events lookout.test.OverlayEvents

---cwd = a fresh copy of the overlay world, src/auth.lua current (no autocmd run), the stand-in gh on
---`index`, then the real setup with `config`.
---@param index lookout.test.OverlayAnswer[]
---@param config table?
---@return WiringCase
local function start(index, config)
  local lookout = require("lookout")
  local r = ow.repo()
  ow.scenario(index)
  world.set_time(ow.T0)
  vim.cmd("noautocmd cd " .. vim.fn.fnameescape(r.dir))
  local events = ow.record_events()
  local buf = open(r, AUTH)
  lookout.setup(config or {})
  return { lookout = lookout, repo = r, buf = buf, events = events }
end

---The peek float's PR (the "#n" its title starts with), or nil.
local function peeked()
  for _, f in ipairs(ow.floats()) do
    local n = vim.trim(f.title):match("^#(%d+) ")
    if n then
      return tonumber(n)
    end
  end
  return nil
end

-- User events ------------------------------------------------------------------------------------------------------

describe("overlay wiring: User events", function()
  it("AS-001: a draw fires LookoutOverlayChanged with the buffer drawn into", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    wait_until("a LookoutOverlayChanged naming the buffer", function()
      return t.events.count("LookoutOverlayChanged", t.buf) > 0
    end)
    eq(LABEL_142, ow.labels(t.buf))
  end)

  it("AS-018: LookoutRefreshed fires once per refresh that ran: not for a BufEnter inside the TTL, again for :Review refresh", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_until("the first LookoutRefreshed", function()
      return t.events.count("LookoutRefreshed") == 1
    end)
    autocmd("BufEnter", t.buf)
    settle(300)
    eq(1, t.events.count("LookoutRefreshed"), "a BufEnter inside the TTL refreshes nothing")
    eq(1, ow.index_queries())
    review("refresh")
    wait_until("a LookoutRefreshed for :Review refresh", function()
      return t.events.count("LookoutRefreshed") == 2
    end)
    eq(2, ow.index_queries())
  end)

  it("AS-020: a buffer that is no repository file is cleared, not drawn, and its statusline is empty", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    autocmd("BufLeave", t.buf)
    local scratch = vim.api.nvim_create_buf(true, true)
    vim.cmd("noautocmd buffer " .. scratch)
    autocmd("BufEnter", scratch)
    settle(300)
    eq({ marks = {}, labels = {} }, ow.view(scratch))
    eq("", t.lookout.overlay_status(), "no status outside a repository file")
    eq({}, messages())
  end)

  it("AS-020: a buffer entered under one repository, then entered again under another without leaving, is dropped by the first one's Overlay and drawn by the second's", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    local second = ow.repo()
    ow.scenario({ { prs = { 170, 171 } } })
    vim.cmd("noautocmd cd " .. vim.fn.fnameescape(second.dir))
    vim.cmd("noautocmd file " .. vim.fn.fnameescape(second:path(AUTH))) -- the buffer is now the second repository's file
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [41] = { "exact:open", "exact:open" } })
    eq("⎇ 2 PRs", t.lookout.overlay_status(), "the second repository's status")
    local refreshed = t.events.count("LookoutRefreshed")
    vim.cmd("noautocmd cd " .. vim.fn.fnameescape(t.repo.dir))
    review("refresh") -- the first repository's Overlay reloads every buffer still entered in it
    wait_until("the first repository's refresh", function()
      return t.events.count("LookoutRefreshed") > refreshed
    end)
    settle(300)
    eq({ [41] = { "exact:open", "exact:open" } }, ow.marks(t.buf), "the first Overlay no longer clears or draws the buffer")
  end)
end)

-- Peek and picker -----------------------------------------------------------------------------------------------------

describe("overlay wiring: peek and picker", function()
  it("AS-004: <leader>rp on a line no PR touches opens nothing and says so in one line", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    vim.api.nvim_win_set_cursor(0, { 45, 0 })
    keys("<leader>rp")
    settle(200)
    eq({}, ow.floats(), "no float")
    eq({ "lookout: no open PR changes line 45" }, messages())
  end)

  it("AS-004: <leader>rP in a file no open PR touches opens no picker and says so in one line", function()
    local t = start({ { prs = { 210, 211 } } })
    autocmd("BufEnter", t.buf)
    wait_until("the overlay drawn", function()
      return t.events.count("LookoutOverlayChanged", t.buf) > 0
    end)
    keys("<leader>rP")
    settle(200)
    eq({}, world.selects(), "no vim.ui.select")
    eq({}, ow.floats(), "no float")
    eq({ "lookout: no open PR changes " .. AUTH }, messages())
  end)

  it("AS-004: choosing a PR in the picker peeks that PR first, and <Tab> cycles to the other PR on its line", function()
    local t = start({ { prs = { 170, 171 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, { [41] = { "exact:open", "exact:open" } })
    keys("<leader>rP")
    local sel = wait_until("the vim.ui.select call", function()
      return world.selects()[1]
    end)
    local second = tonumber(sel.opts.format_item(sel.items[2]):match("^#(%d+)"))
    sel.choose(2)
    wait_until("the peek on #" .. second, function()
      return peeked() == second
    end, ow.floats)
    keys("<Tab>")
    local other = second == 170 and 171 or 170
    wait_until("the peek cycled to #" .. other, function()
      return peeked() == other
    end, ow.floats)
  end)

  it("AS-004: a picked PR that marks no line in the file (its changes already in my branch) opens no peek and says so in one line", function()
    local t = start({ { prs = { 142 } } })
    -- a local branch (not #142's own) at #142's head: the PR still lists the file, but its diff from the
    -- merge base is empty, so it touches the file and marks no line
    t.repo:branch("local/merged", ow.head(142))
    t.repo:checkout("local/merged")
    autocmd("BufEnter", t.buf)
    wait_until("the overlay drawn", function()
      return t.events.count("LookoutOverlayChanged", t.buf) > 0
    end)
    eq({}, ow.marks(t.buf))
    keys("<leader>rP")
    local sel = wait_until("the vim.ui.select call", function()
      return world.selects()[1]
    end)
    eq(1, #sel.items, "#142 still touches the file")
    sel.choose(1)
    settle(200)
    eq({}, ow.floats(), "no float")
    eq({ "lookout: PR #142 has no marked line in this file" }, messages())
  end)

  it("AS-004: o in the peek hands the review open handler the PR, this file and the PR's line", function()
    local opened = {}
    package.preload[REVIEW_WIRING] = function()
      return {
        attach = function(deps)
          deps.review_command("open", function(command, session, _, at)
            opened[#opened + 1] = { command = command, session = session ~= nil, at = at }
          end)
        end,
      }
    end
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    vim.api.nvim_win_set_cursor(0, { 41, 0 })
    keys("<leader>rp")
    wait_until("the peek on #142", function()
      return peeked() == 142
    end, ow.floats)
    keys("o")
    wait_until("the open handler", function()
      return opened[1]
    end)
    eq({ { command = { kind = "open", request = { kind = "pr", number = 142 } }, session = true, at = { path = AUTH, line = 41 } } }, opened)
    eq({}, ow.floats(), "the peek closed")
  end)
end)

-- Labels, keys and highlights ---------------------------------------------------------------------------------------

describe("overlay wiring: labels, keys and highlights", function()
  it("AS-009: labels hidden by the toggle stay hidden in an overlay built after it, another repository's", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    keys("<leader>rv")
    wait_until("the labels hidden", function()
      return next(ow.labels(t.buf)) == nil
    end)
    autocmd("BufLeave", t.buf)
    local second = ow.repo()
    vim.cmd("noautocmd cd " .. vim.fn.fnameescape(second.dir))
    local buf = open(second, AUTH)
    autocmd("BufEnter", buf)
    wait_marks(buf, MARKS_142)
    eq({}, ow.labels(buf), "the second repository's labels start hidden")
    keys("<leader>rv")
    wait_until("the labels back", function()
      return vim.deep_equal(LABEL_142, ow.labels(buf))
    end, function()
      return ow.view(buf)
    end)
  end)

  it("FR-005: a second setup with a remapped toggle unmaps the first setup's lhs and maps the new one", function()
    local t = start({ { prs = { 142 } } })
    truthy(vim.fn.maparg("<leader>rv", "n") ~= "", "<leader>rv mapped by the first setup")
    t.lookout.setup({ keys = { toggle_virt_text = "<leader>xv", peek = false } })
    eq("", vim.fn.maparg("<leader>rv", "n"), "<leader>rv unmapped")
    eq("", vim.fn.maparg("<leader>rp", "n"), "peek = false unmaps <leader>rp")
    truthy(vim.fn.maparg("<leader>xv", "n") ~= "", "<leader>xv mapped")
    truthy(vim.fn.maparg("]p", "n") ~= "", "]p still mapped")
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    keys("<leader>xv")
    wait_until("the labels hidden", function()
      return next(ow.labels(t.buf)) == nil
    end)
  end)

  it("FR-003: the nine sign groups are defined by setup and defined again after a colorscheme cleared them", function()
    start({ { prs = { 142 } } })
    for _, kind in ipairs({ "Exact", "Nearby", "Insert" }) do
      for _, style in ipairs({ "Open", "Draft", "Mine" }) do
        truthy(next(vim.api.nvim_get_hl(0, { name = "LookoutOverlay" .. kind .. style })) ~= nil, kind .. style .. " defined")
      end
    end
    vim.cmd("highlight clear")
    eq({}, vim.api.nvim_get_hl(0, { name = "LookoutOverlayExactOpen" }), "cleared")
    autocmd("ColorScheme")
    truthy(next(vim.api.nvim_get_hl(0, { name = "LookoutOverlayExactOpen" })) ~= nil, "defined again")
  end)
end)

-- Commands --------------------------------------------------------------------------------------------------------------

describe("overlay wiring: commands", function()
  it("FR-072: :Lookout log opens the log float listing the git and gh runs of a refresh", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    vim.cmd("Lookout log")
    local log = wait_until("the log float", function()
      return vim.iter(ow.floats()):find(function(f)
        return vim.trim(f.title) == "lookout log"
      end)
    end, ow.floats)
    truthy(#log.lines > 1, "one row per run")
    truthy(vim.iter(log.lines):any(function(l)
      return l:find("gh", 1, true) ~= nil
    end), "a gh run is listed")
  end)

  it("FR-100: :Lookout log lists the current directory's Session's log notes beside its runs", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    local _, ports = t.lookout.health_deps().session_for(t.repo.dir)
    assert(ports, "the current directory's Session").log("store x dropped drafts lookout-bad-draft: commit is not a SHA")
    vim.cmd("Lookout log")
    local log = wait_until("the log float", function()
      return vim.iter(ow.floats()):find(function(f)
        return vim.trim(f.title) == "lookout log"
      end)
    end, ow.floats)
    truthy(vim.iter(log.lines):any(function(l)
      return l:find("lookout-bad-draft", 1, true) ~= nil
    end), "the note is listed: " .. vim.inspect(log.lines))
    truthy(vim.iter(log.lines):any(function(l)
      return l:find("gh", 1, true) ~= nil and l:find("ms /", 1, true) ~= nil
    end), "the runs are listed too")
  end)

  it("a PR whose hunks cannot be read (not object_missing) is left out and the Session's log says which and why", function()
    -- The HunkCache stood in, answering every PR's hunks with a local failure, so the real wiring and
    -- the real Overlay meet a failure no repository state gives reliably.
    package.loaded[HUNK_CACHE], package.loaded[OVERLAY_WIRING] = nil, nil
    package.preload[HUNK_CACHE] = function()
      return {
        new = function()
          return {
            hunks = function(_, _, _, cb)
              cb({ ok = false, error = { kind = "local_failed", op = "diff", detail = "git exited 128" } })
            end,
          }
        end,
      }
    end
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    local _, ports = t.lookout.health_deps().session_for(t.repo.dir)
    local note = wait_until("the failure's log note", function()
      return vim.iter(assert(ports).log.notes()):find(function(n)
        return n.line:find("PR #142's hunks in " .. AUTH, 1, true) ~= nil
      end)
    end, function()
      return ports.log.notes()
    end)
    truthy(note.line:find("left out of the overlay", 1, true) and note.line:find("git exited 128", 1, true), note.line)
    eq({}, ow.marks(t.buf))
    eq({}, messages(), "logged, not notified")
  end)

  it("FR-100: :Lookout log from a directory that is gone (no Session) lists the runs and no notes", function()
    local t = start({ { prs = { 142 } } })
    autocmd("BufEnter", t.buf)
    wait_marks(t.buf, MARKS_142)
    local gone = world.tmpdir("gone")
    vim.cmd("noautocmd cd " .. vim.fn.fnameescape(gone))
    vim.fn.delete(gone, "rf")
    local _, ports = t.lookout.health_deps().session_for(vim.fn.getcwd())
    eq(nil, ports, "no Session for a directory that is gone")
    local ok, err = pcall(vim.cmd, "Lookout log")
    vim.cmd("noautocmd cd " .. vim.fn.fnameescape(t.repo.dir))
    eq(true, ok, "the log opens without a Session: " .. tostring(err))
    local log = wait_until("the log float", function()
      return vim.iter(ow.floats()):find(function(f)
        return vim.trim(f.title) == "lookout log"
      end)
    end, ow.floats)
    truthy(vim.iter(log.lines):all(function(l)
      return l:find("ms /", 1, true) ~= nil
    end), "every row is a run: " .. vim.inspect(log.lines))
  end)
end)
