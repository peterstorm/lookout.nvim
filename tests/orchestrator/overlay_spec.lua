-- Overlay orchestrator (orchestrator/overlay.lua; FR-001 to FR-012, NFR-006, AD-11): per-buffer marks,
-- labels, status, peek and picker models. Driven through Overlay.new over plain fakes: a Session whose
-- index state the test sets and whose refreshed subscribers it fires, a HunkCache answering each PR's
-- PrHunks (at once, or held until released), a view recording every draw and clear, and buffer
-- snapshots from a table. The real screen, git and gh are CT-2's and CT-3's.

local MODULE = "lookout.orchestrator.overlay"

local config = require("lookout.core.config")

local PATH = "src/a.lua"
local NOW = 1765411200
local UPDATED = NOW - 2 * 86400 - 3600 -- "2d ago"
local REPO = { host = "github.com", owner = "acme", name = "widgets" }

---src/a.lua at the merge base: "line 1" .. "line 20". One table, as the HunkCache shares base lines.
local BASE = {}
for i = 1, 20 do
  BASE[i] = "line " .. i
end

local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

---A PR hunk replacing base lines first.. with `new_lines` (as many).
local function modify(first, new_lines)
  local n = #new_lines
  return {
    old_start = first,
    old_count = n,
    new_start = first,
    new_count = n,
    old_lines = vim.list_slice(BASE, first, first + n - 1),
    new_lines = new_lines,
  }
end

---A PR hunk adding `new_lines` after base line `after`.
local function addition(after, new_lines)
  return { old_start = after, old_count = 0, new_start = after + 1, new_count = #new_lines, old_lines = {}, new_lines = new_lines }
end

---A PrSummary of PR n touching PATH; `over` replaces any field.
local function pr(n, over)
  local p = {
    number = n,
    title = "title " .. n,
    author = { kind = "user", login = "user" .. n },
    is_draft = false,
    head_ref = "feature/" .. n,
    head_oid = sha(n),
    base_ref = "main",
    updated_at = UPDATED,
    review_requested = false,
    viewer_is_author = false,
    files = { { path = PATH, additions = 2, deletions = 2 } },
    files_truncated = false,
  }
  return vim.tbl_extend("force", p, over or {})
end

---PrHunks of `hunks` over BASE.
local function pr_hunks(hunks, over)
  return {
    merge_base = sha(100),
    diff = vim.tbl_extend("force", { path = PATH, status = "M", binary = false, hunks = hunks }, over or {}),
    base_lines = BASE,
  }
end

---HunkCache answers that failed: of a kind only the log tells while the PR's marks stay, and an
---object_missing of PR #2's head, which its asker always shows (FR-074).
local FAILED = err({ kind = "fetch_failed", from = "remote", op = "merge_base", detail = "timeout" })
local MISSING = err({ kind = "object_missing", sha = sha(2), pr = 2 })

local function fresh(prs)
  return { kind = "fresh", index = { prs = prs, total_open = #prs, shown = #prs }, at = NOW, tried_at = NOW }
end

---The PRs most testcases use: #1 rewrites lines 5-6, #2 adds three lines after line 10, #3 (a draft)
---rewrites line 15.
local PR1 = pr(1, { title = "refactor a" })
local PR2 = pr(2, { title = "adds b", files = { { path = PATH, additions = 3, deletions = 0 } } })
local PR3 = pr(3, { title = "wip", is_draft = true, files = { { path = PATH, additions = 1, deletions = 1 } } })

local ANSWERS = {
  [1] = pr_hunks({ modify(5, { "LINE 5", "LINE 6" }) }),
  [2] = pr_hunks({ addition(10, { "new a", "new b", "new c" }) }),
  [3] = pr_hunks({ modify(15, { "LINE 15" }) }),
}

---@class OverlayWorld
---@field overlay lookout.OverlayOrchestrator
---@field state lookout.IndexState
---@field head lookout.HeadState
---@field buffers table<integer, { path: string?, lines: string[], changedtick: integer }>
---@field answers table<integer, any>     PR number -> PrHunks, or a lookout.Result
---@field calls { pr: integer, path: string }[]
---@field draws { bufnr: integer, ov: lookout.Overlay, opts: { virt_text: boolean } }[]
---@field clears integer[]
---@field logged string[]  every line the Overlay wrote to its log port
---@field backgrounds lookout.Error[]  every failure the Overlay passed to its background port
---@field hold boolean
---@field held fun()[]
---@field now integer  what ports.now answers: NOW unless the test moves it
---@field labels boolean  what ports.labels answers: the wiring's one labels state, seeded from config.virt_text unless opts.labels names it

---@param opts { state: lookout.IndexState?, config: table?, answers: table?, lines: string[]?, path: string?, head: lookout.HeadState?, labels: boolean? }?
---@return OverlayWorld
local function world(opts)
  opts = opts or {}
  -- buffer 1's path: PATH by default; `false` (a table cannot hold nil) means no repository file
  local path = PATH
  if opts.path ~= nil then
    path = opts.path or nil
  end
  local w = {
    state = opts.state or fresh({ PR1, PR2, PR3 }),
    head = opts.head or { kind = "branch", name = "main", oid = sha(50) },
    buffers = { [1] = { path = path, lines = opts.lines or vim.list_slice(BASE), changedtick = 1 } },
    answers = opts.answers or ANSWERS,
    calls = {},
    draws = {},
    clears = {},
    logged = {},
    backgrounds = {},
    hold = false,
    held = {},
    now = NOW,
  }
  local listeners = {}
  local session = {}
  function session:index_state()
    return w.state
  end
  function session:facts()
    return { head = w.head, default_branch = "main", github = { reason = "origin", repo = REPO, fetch = { kind = "remote", remote = "origin" } } }
  end
  function session:on_refreshed(fn)
    listeners[#listeners + 1] = fn
    return function() end
  end
  function w.refresh(state)
    w.state = state
    for _, fn in ipairs(listeners) do
      fn(state)
    end
  end
  local cache = {}
  function cache:hunks(p, path, cb)
    w.calls[#w.calls + 1] = { pr = p.number, path = path }
    local a = w.answers[p.number]
    local r = (type(a) == "table" and a.ok ~= nil) and a or ok(a)
    if w.hold then
      w.held[#w.held + 1] = function()
        cb(r)
      end
    else
      cb(r)
    end
  end
  function w.release()
    while #w.held > 0 do
      table.remove(w.held, 1)()
    end
  end
  local view = {
    draw = function(bufnr, ov, o)
      w.draws[#w.draws + 1] = { bufnr = bufnr, ov = ov, opts = o }
    end,
    clear = function(bufnr)
      w.clears[#w.clears + 1] = bufnr
    end,
  }
  local function snapshot(bufnr)
    local b = w.buffers[bufnr]
    return b and { bufnr = bufnr, path = b.path, lines = vim.list_slice(b.lines), changedtick = b.changedtick }
  end
  local cfg = assert(config.parse(opts.config or {}).value)
  if opts.labels == nil then
    w.labels = cfg.virt_text
  else
    w.labels = opts.labels
  end
  w.overlay = require(MODULE).new(session, cache, {
    view = view,
    snapshot = snapshot,
    config = cfg,
    now = function()
      return w.now
    end,
    labels = function()
      return w.labels
    end,
    log = function(line)
      w.logged[#w.logged + 1] = line
    end,
    background = function(e)
      w.backgrounds[#w.backgrounds + 1] = e
    end,
  })
  function w.edit(bufnr, start, finish, replacement)
    local b = w.buffers[bufnr]
    local lines = vim.list_slice(b.lines, 1, start)
    vim.list_extend(lines, replacement)
    vim.list_extend(lines, vim.list_slice(b.lines, finish + 1))
    b.lines, b.changedtick = lines, b.changedtick + 1
  end
  function w.last(bufnr)
    for i = #w.draws, 1, -1 do
      if w.draws[i].bufnr == bufnr then
        return w.draws[i]
      end
    end
  end
  function w.drawn(bufnr)
    return #vim.tbl_filter(function(d)
      return d.bufnr == bufnr
    end, w.draws)
  end
  return w
end

---Marks as { [line] = { "kind:style:pr", ... } }.
local function marks(ov)
  local out = {}
  for _, m in ipairs(ov.marks) do
    out[m.line] = out[m.line] or {}
    table.insert(out[m.line], ("%s:%s:%d"):format(m.kind, m.style, m.pr))
  end
  return out
end

local function labels(ov)
  local out = {}
  for _, l in ipairs(ov.labels) do
    out[l.line] = l.text
  end
  return out
end

local function numbers(prs)
  return vim.tbl_map(function(p)
    return p.number
  end, prs)
end

---The PR numbers of picker entries (or anything else carrying a PrSummary as `pr`), in order.
local function pr_numbers(entries)
  return vim.tbl_map(function(e)
    return e.pr.number
  end, entries)
end

---The PR number of each HunkCache call, in call order.
local function calls_prs(w)
  return vim.tbl_map(function(c)
    return c.pr
  end, w.calls)
end

local ALL_THREE = {
  [5] = { "exact:open:1" },
  [6] = { "exact:open:1" },
  [10] = { "insert:open:2" },
  [15] = { "exact:draft:3" },
}

-- Entering a buffer -----------------------------------------------------------------------------------

describe("overlay: entering a buffer", function()
  it("FR-001: draws each touching PR's hunks mapped onto the buffer, labels shown by default", function()
    local w = world()
    w.overlay:buf_enter(1)
    eq(1, #w.draws)
    eq(1, w.draws[1].bufnr)
    eq(ALL_THREE, marks(w.draws[1].ov))
    eq({ [5] = "#1 user1 · refactor a", [10] = "#2 adds 3 lines", [15] = "#3 user3 · wip" }, labels(w.draws[1].ov))
    eq({ virt_text = true }, w.draws[1].opts)
    eq({ { pr = 1, path = PATH }, { pr = 2, path = PATH }, { pr = 3, path = PATH } }, w.calls)
  end)

  it("FR-001: unsaved edits made before entering are included in the mapping", function()
    local lines = vim.list_slice(BASE)
    table.insert(lines, 1, "-- unsaved one")
    table.insert(lines, 1, "-- unsaved two")
    local w = world({ lines = lines })
    w.overlay:buf_enter(1)
    eq({ [7] = { "exact:open:1" }, [8] = { "exact:open:1" }, [12] = { "insert:open:2" }, [17] = { "exact:draft:3" } }, marks(w.last(1).ov))
  end)

  it("FR-002: lines rewritten locally get the nearby mark on their replacement", function()
    local lines = vim.list_slice(BASE)
    lines[5], lines[6] = "mine 5", "mine 6"
    local w = world({ lines = lines, state = fresh({ PR1 }) })
    w.overlay:buf_enter(1)
    eq({ [5] = { "nearby:open:1" }, [6] = { "nearby:open:1" } }, marks(w.last(1).ov))
  end)

  it("FR-006: the PR whose branch is checked out is left out and never asked about", function()
    local own = pr(7, { head_ref = "feature/7" })
    local w = world({
      state = fresh({ PR1, own }),
      head = { kind = "branch", name = "feature/7", oid = sha(60) },
      answers = { [1] = ANSWERS[1], [7] = pr_hunks({ modify(12, { "LINE 12" }) }) },
    })
    w.overlay:buf_enter(1)
    eq({ [5] = { "exact:open:1" }, [6] = { "exact:open:1" } }, marks(w.last(1).ov))
    eq({ 1 }, calls_prs(w))
  end)

  it("FR-006: on a detached HEAD no PR is the checked-out one", function()
    local w = world({ state = fresh({ PR1 }), head = { kind = "detached", oid = sha(60) } })
    w.overlay:buf_enter(1)
    eq({ [5] = { "exact:open:1" }, [6] = { "exact:open:1" } }, marks(w.last(1).ov))
  end)

  it("FR-003: a PR the viewer authored is drawn as mine, a draft of theirs too", function()
    local own = pr(4, { viewer_is_author = true })
    local own_draft = pr(5, { viewer_is_author = true, is_draft = true })
    local w = world({
      state = fresh({ own, own_draft, PR3 }),
      answers = { [4] = pr_hunks({ modify(2, { "LINE 2" }) }), [5] = pr_hunks({ modify(8, { "LINE 8" }) }), [3] = ANSWERS[3] },
    })
    w.overlay:buf_enter(1)
    eq({ [2] = { "exact:mine:4" }, [8] = { "exact:mine:5" }, [15] = { "exact:draft:3" } }, marks(w.last(1).ov))
  end)

  it("FR-007: with include_drafts = false a draft PR is neither asked about, drawn nor counted", function()
    local w = world({ config = { include_drafts = false } })
    w.overlay:buf_enter(1)
    eq({ [5] = { "exact:open:1" }, [6] = { "exact:open:1" }, [10] = { "insert:open:2" } }, marks(w.last(1).ov))
    eq({ 1, 2 }, calls_prs(w))
    eq("⎇ 2 PRs", w.overlay:status(1))
  end)

  it("FR-001: a PR that renamed the viewed file from its previous path is asked about under its new path", function()
    local renamed = pr(8, { files = { { path = "src/b.lua", previous_path = PATH, additions = 1, deletions = 1 } } })
    local w = world({
      state = fresh({ renamed }),
      answers = { [8] = pr_hunks({ modify(18, { "LINE 18" }) }, { path = "src/b.lua", old_path = PATH, status = "R" }) },
    })
    w.overlay:buf_enter(1)
    eq({ { pr = 8, path = "src/b.lua" } }, w.calls)
    eq({ [18] = { "exact:open:8" } }, marks(w.last(1).ov))
  end)

  it("a PR whose file list names neither the path nor more files is not asked about", function()
    local other = pr(9, { files = { { path = "src/other.lua", additions = 1, deletions = 0 } } })
    local w = world({ state = fresh({ other }) })
    w.overlay:buf_enter(1)
    eq({}, w.calls)
    eq({}, w.last(1).ov.marks)
  end)

  it("a PR with more files than its list holds is asked about the path and counts only when it has hunks there", function()
    local listed = { { path = "src/other.lua", additions = 1, deletions = 0 } }
    local touching = pr(4, { files = listed, files_truncated = true })
    local untouched = pr(5, { files = listed, files_truncated = true })
    local w = world({
      state = fresh({ touching, untouched }),
      answers = { [4] = pr_hunks({ modify(2, { "LINE 2" }) }), [5] = pr_hunks({}) },
    })
    w.overlay:buf_enter(1)
    eq({ { pr = 4, path = PATH }, { pr = 5, path = PATH } }, w.calls)
    eq({ [2] = { "exact:open:4" } }, marks(w.last(1).ov))
    eq("⎇ 1 PR", w.overlay:status(1))
    eq({ 4 }, pr_numbers(w.overlay:touching(1)))
  end)

  it("a PR whose list renames a file, naming only its new path, is asked about the path and counts only when it has hunks there", function()
    local renaming = pr(6, { files = { { path = "src/b.lua", renamed = true, additions = 1, deletions = 1 } } })
    local elsewhere = pr(7, { files = { { path = "src/c.lua", renamed = true, additions = 0, deletions = 0 } } })
    local w = world({
      state = fresh({ renaming, elsewhere }),
      answers = {
        [6] = pr_hunks({ modify(18, { "LINE 18" }) }, { path = "src/b.lua", old_path = PATH, status = "R" }),
        [7] = pr_hunks({}),
      },
    })
    w.overlay:buf_enter(1)
    eq({ { pr = 6, path = PATH }, { pr = 7, path = PATH } }, w.calls)
    eq({ [18] = { "exact:open:6" } }, marks(w.last(1).ov))
    eq("⎇ 1 PR", w.overlay:status(1))
    local entries = w.overlay:touching(1)
    eq({ 6 }, pr_numbers(entries))
    truthy(entries[1].text:find("+1 −1", 1, true), entries[1].text)
  end)

  it("a PR whose hunks fail on its first load is left out while the others are drawn; the log names the PR, the path and why, and background is told", function()
    for _, failure in ipairs({ FAILED, MISSING }) do
      local w = world({ answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = failure }) })
      w.overlay:buf_enter(1)
      eq({ [5] = { "exact:open:1" }, [6] = { "exact:open:1" }, [15] = { "exact:draft:3" } }, marks(w.last(1).ov))
      eq("⎇ 2 PRs", w.overlay:status(1))
      local why = require("lookout.core.result").describe(failure.error)
      eq({ ("overlay: PR #2's hunks in %s could not be read, so it is left out of the overlay: %s"):format(PATH, why) }, w.logged)
      eq({ failure.error }, w.backgrounds)
    end
  end)

  it("each load whose hunks fail logs again: the HunkCache keeps no failure, so each refresh asks and fails anew", function()
    local w = world({ answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = FAILED }) })
    w.overlay:buf_enter(1)
    w.refresh(fresh({ PR1, PR2, PR3 }))
    eq(2, #w.logged)
    eq(w.logged[1], w.logged[2])
  end)

  it("a binary file the PR changes has no hunks: listed, counted, and marks nothing", function()
    local w = world({ state = fresh({ PR1 }), answers = { [1] = pr_hunks({}, { binary = true }) } })
    w.overlay:buf_enter(1)
    eq({}, w.last(1).ov.marks)
    eq("⎇ 1 PR", w.overlay:status(1))
  end)

  it("a buffer that is no repository file is neither asked about nor drawn", function()
    local w = world({ path = false })
    w.overlay:buf_enter(1)
    eq({}, w.calls)
    eq({}, w.draws)
    eq({}, w.clears)
  end)

  it("with no index yet nothing is drawn; the refresh that brings one draws the entered buffer", function()
    local w = world({ state = { kind = "empty" } })
    w.overlay:buf_enter(1)
    eq({}, w.draws)
    w.refresh(fresh({ PR1 }))
    eq({ [5] = { "exact:open:1" }, [6] = { "exact:open:1" } }, marks(w.last(1).ov))
  end)

  it("the lines mapped are the buffer's when the hunks answer, edits made while they load included", function()
    local w = world()
    w.hold = true
    w.overlay:buf_enter(1)
    eq({}, w.draws)
    w.edit(1, 0, 0, { "-- typed while loading" })
    w.release()
    eq({ [6] = { "exact:open:1" }, [7] = { "exact:open:1" }, [11] = { "insert:open:2" }, [16] = { "exact:draft:3" } }, marks(w.last(1).ov))
  end)
end)

-- Stale work (NFR-006) --------------------------------------------------------------------------------

describe("overlay: stale work", function()
  it("NFR-006: work for a buffer left mid-load is thrown away, never drawn", function()
    local w = world()
    w.hold = true
    w.overlay:buf_enter(1)
    w.overlay:buf_leave(1)
    w.release()
    eq({}, w.draws)
  end)

  it("NFR-006: a buffer entered next gets none of the left buffer's late work", function()
    local w = world()
    w.buffers[2] = { path = "src/other.lua", lines = { "other" }, changedtick = 1 }
    w.hold = true
    w.overlay:buf_enter(1)
    w.overlay:buf_leave(1)
    w.overlay:buf_enter(2)
    w.release()
    eq(0, w.drawn(1))
    eq(1, w.drawn(2))
    eq({ marks = {}, labels = {}, regions = {} }, w.last(2).ov)
  end)

  it("NFR-006: entering again supersedes the load in flight: one draw, from the latest load", function()
    local w = world()
    w.hold = true
    w.overlay:buf_enter(1)
    w.overlay:buf_enter(1)
    w.release()
    eq(1, w.drawn(1))
    eq(ALL_THREE, marks(w.last(1).ov))
  end)

  it("NFR-006: a left buffer is not recomputed after a refresh, nor remapped on a late edit", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.overlay:buf_leave(1)
    w.refresh(fresh({ PR1 }))
    w.edit(1, 0, 0, { "-- late" })
    w.overlay:buf_changed(1)
    eq(1, w.drawn(1))
  end)
end)

describe("overlay: defects", function()
  it("AS-027: a defect in a load surfaces on the main loop, not in the HunkCache that answered it, and the next load draws", function()
    local w = world({ state = fresh({ PR1 }) })
    local lines = w.buffers[1].lines
    w.hold = true
    w.overlay:buf_enter(1)
    w.buffers[1].lines = nil -- the snapshot taken once the hunks answer raises
    local real, scheduled = vim.schedule, {}
    vim.schedule = function(f)
      scheduled[#scheduled + 1] = f
    end
    local fine, why = pcall(w.release)
    vim.schedule = real
    truthy(fine, why)
    eq({ 1, 0 }, { #scheduled, #w.draws })
    local returned, raised = pcall(scheduled[1])
    eq(false, returned)
    truthy(tostring(raised):find("stack traceback", 1, true), tostring(raised))

    w.buffers[1].lines = lines
    w.overlay:buf_enter(1)
    w.release()
    eq(1, w.drawn(1))
  end)
end)

-- Edits -----------------------------------------------------------------------------------------------

describe("overlay: edits", function()
  it("FR-009: an edit remaps the marks onto the new lines by drift alone, asking no hunks", function()
    local w = world()
    w.overlay:buf_enter(1)
    local asked = #w.calls
    w.edit(1, 0, 0, { "-- one", "-- two" })
    w.overlay:buf_changed(1)
    eq(2, w.drawn(1))
    eq(asked, #w.calls)
    eq({ [7] = { "exact:open:1" }, [8] = { "exact:open:1" }, [12] = { "insert:open:2" }, [17] = { "exact:draft:3" } }, marks(w.last(1).ov))
  end)

  it("FR-002: an unsaved rewrite of a PR's lines turns its marks nearby", function()
    local w = world({ state = fresh({ PR1 }) })
    w.overlay:buf_enter(1)
    w.edit(1, 4, 6, { "mine a", "mine b", "mine c" })
    w.overlay:buf_changed(1)
    eq({ [5] = { "nearby:open:1" }, [6] = { "nearby:open:1" }, [7] = { "nearby:open:1" } }, marks(w.last(1).ov))
  end)

  it("an edit before anything was loaded draws nothing", function()
    local w = world()
    w.hold = true
    w.overlay:buf_enter(1)
    w.overlay:buf_changed(1)
    eq({}, w.draws)
  end)

  it("law: remapping after any edits equals entering afresh on the edited lines", function()
    property(function(rand)
      local lines = vim.list_slice(BASE)
      local edits = {}
      for _ = 1, rand(1, 4) do
        local start = rand(0, #lines - 1)
        local finish = math.min(#lines, start + rand(0, 3))
        local replacement = {}
        for k = 1, rand(0, 3) do
          replacement[k] = ("edit %d"):format(rand(1, 1000))
        end
        if #lines - (finish - start) + #replacement < 1 then
          replacement = { "kept" }
        end
        edits[#edits + 1] = { start = start, finish = finish, replacement = replacement }
        local next_lines = vim.list_slice(lines, 1, start)
        vim.list_extend(next_lines, replacement)
        vim.list_extend(next_lines, vim.list_slice(lines, finish + 1))
        lines = next_lines
      end
      return { edits = edits, lines = lines }
    end, function(case)
      local w = world()
      w.overlay:buf_enter(1)
      for _, e in ipairs(case.edits) do
        w.edit(1, e.start, e.finish, e.replacement)
        w.overlay:buf_changed(1)
      end
      local entered = world({ lines = case.lines })
      entered.overlay:buf_enter(1)
      eq(entered.last(1).ov, w.last(1).ov)
      eq(3, #w.calls, "no hunks asked for an edit")
    end)
  end)
end)

-- The buffer's path -------------------------------------------------------------------------------------

describe("overlay: the buffer's path", function()
  local PATH_B = "src/b.lua"
  local PR_B = pr(6, { title = "b", files = { { path = PATH_B, additions = 1, deletions = 1 } } })
  local ANSWERS_B = vim.tbl_extend("force", {}, ANSWERS, { [6] = pr_hunks({ modify(3, { "B 3" }) }, { path = PATH_B }) })

  it("FR-009: an edit after the buffer became another file clears its marks asking nothing; the next refresh loads its new path", function()
    local w = world({ state = fresh({ PR1, PR_B }), answers = ANSWERS_B })
    w.overlay:buf_enter(1)
    w.buffers[1].path = PATH_B
    w.edit(1, 0, 0, { "-- top" })
    w.overlay:buf_changed(1)
    eq({ 1 }, w.clears)
    eq({ { pr = 1, path = PATH } }, w.calls)
    eq("", w.overlay:status(1))
    eq({}, w.overlay:prs_at(1, 6))
    eq(nil, w.overlay:peek(1, 6, 1))
    eq({}, w.overlay:touching(1))
    w.refresh(fresh({ PR1, PR_B }))
    eq({ { pr = 1, path = PATH }, { pr = 6, path = PATH_B } }, w.calls)
    eq({ [4] = { "exact:open:6" } }, marks(w.last(1).ov))
  end)

  it("an edit after the buffer stopped being a repository file clears its marks", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.buffers[1].path = nil
    w.overlay:buf_changed(1)
    eq({ 1 }, w.clears)
    eq("", w.overlay:status(1))
    eq({}, w.overlay:prs_at(1, 5))
  end)

  it("a buffer that became another file while its hunks loaded is loaded again under its new path", function()
    local w = world({ state = fresh({ PR1, PR_B }), answers = ANSWERS_B })
    w.hold = true
    w.overlay:buf_enter(1)
    w.buffers[1].path = PATH_B
    w.release()
    eq({ { pr = 1, path = PATH }, { pr = 6, path = PATH_B } }, w.calls)
    eq(1, w.drawn(1))
    eq({ [3] = { "exact:open:6" } }, marks(w.last(1).ov))
    eq("⎇ 1 PR", w.overlay:status(1))
  end)

  it("a buffer that stopped being a repository file while its hunks loaded draws nothing", function()
    local w = world()
    w.hold = true
    w.overlay:buf_enter(1)
    w.buffers[1].path = nil
    w.release()
    eq({}, w.draws)
    eq({}, w.clears)
    eq("", w.overlay:status(1))
  end)

  it("entering again after leaving loads afresh and draws", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.overlay:buf_leave(1)
    w.overlay:buf_enter(1)
    eq(2, w.drawn(1))
    eq(6, #w.calls)
    eq(ALL_THREE, marks(w.last(1).ov))
    eq("⎇ 3 PRs", w.overlay:status(1))
  end)

  it("NFR-006: entering again after leaving mid-load draws once, from the latest load", function()
    local w = world()
    w.hold = true
    w.overlay:buf_enter(1)
    w.overlay:buf_leave(1)
    w.overlay:buf_enter(1)
    w.release()
    eq(1, w.drawn(1))
    eq(ALL_THREE, marks(w.last(1).ov))
  end)
end)

-- Refreshes ---------------------------------------------------------------------------------------------

describe("overlay: refreshes", function()
  it("FR-009: a refresh recomputes every entered buffer without entering it again", function()
    local w = world({ state = fresh({ PR1 }) })
    w.overlay:buf_enter(1)
    w.refresh(fresh({ PR1, PR2 }))
    eq(2, w.drawn(1))
    eq({ [5] = { "exact:open:1" }, [6] = { "exact:open:1" }, [10] = { "insert:open:2" } }, marks(w.last(1).ov))
  end)

  it("SC-007: a failed refresh keeps the last marks drawn (stale index), and stale status shows the age", function()
    local w = world({ state = fresh({ PR1, PR2, PR3 }) })
    w.overlay:buf_enter(1)
    local shown = w.last(1).ov
    local index = w.state.index
    w.refresh({ kind = "stale", index = index, at = NOW, tried_at = NOW + 540, error = { kind = "fetch_failed", from = "gh", detail = "network" } })
    eq(shown, w.last(1).ov)
    w.now = NOW + 540
    eq("⎇ 3 PRs · stale 9m", w.overlay:status(1))
  end)

  it("SC-007: a refresh leaving no index (failing) draws nothing and keeps the marks", function()
    local w = world({ state = { kind = "empty" } })
    w.overlay:buf_enter(1)
    w.refresh({ kind = "failing", tried_at = NOW, error = { kind = "fetch_failed", from = "gh", detail = "network" } })
    eq({}, w.draws)
    eq({}, w.clears)
  end)

  it("SC-007: a PR whose hunks fail on a refresh keeps the hunks it had: drawn, counted, peeked and listed", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = FAILED })
    w.refresh(fresh({ PR1, PR2, PR3 }))
    eq(2, w.drawn(1))
    eq(ALL_THREE, marks(w.last(1).ov))
    eq("⎇ 3 PRs", w.overlay:status(1))
    eq(PR2, assert(w.overlay:peek(1, 10, 1)).pr)
    eq({ 1, 2, 3 }, pr_numbers(w.overlay:touching(1)))
    eq(1, #w.logged)
    truthy(w.logged[1]:find("PR #2's hunks in " .. PATH .. " could not be read, so the marks its last load drew stay", 1, true), w.logged[1])
    eq({}, w.backgrounds, "the marks stay: only the log tells it")
  end)

  it("FR-074: a commit missing on a refresh keeps the PR's marks and is told to background: nobody else shows it", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = MISSING })
    w.refresh(fresh({ PR1, PR2, PR3 }))
    eq(ALL_THREE, marks(w.last(1).ov))
    eq(1, #w.logged)
    eq({ MISSING.error }, w.backgrounds)
  end)

  it("SC-007: kept hunks are remapped by later edits, and dropped once their PR leaves the index", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = FAILED })
    w.refresh(fresh({ PR1, PR2, PR3 }))
    w.edit(1, 0, 0, { "-- top" })
    w.overlay:buf_changed(1)
    eq({ [6] = { "exact:open:1" }, [7] = { "exact:open:1" }, [11] = { "insert:open:2" }, [16] = { "exact:draft:3" } }, marks(w.last(1).ov))
    w.refresh(fresh({ PR1, PR3 }))
    eq({ [6] = { "exact:open:1" }, [7] = { "exact:open:1" }, [16] = { "exact:draft:3" } }, marks(w.last(1).ov))
  end)

  it("FR-073: when the overlay is switched off, every entered buffer is cleared", function()
    local w = world()
    w.overlay:buf_enter(1)
    w.refresh({ kind = "off", reason = { kind = "gh_missing" } })
    eq({ 1 }, w.clears)
    eq("", w.overlay:status(1))
    eq({}, w.overlay:prs_at(1, 5))
  end)
end)

-- Labels (CT-2 rev 8: ports.labels is the one labels state; the Overlay keeps no copy) ----------------

describe("overlay: labels", function()
  it("FR-005: labels_changed redraws every loaded buffer's same overlay with the labels port's state, asking nothing", function()
    local w = world()
    w.buffers[2] = { path = PATH, lines = vim.list_slice(BASE), changedtick = 1 }
    w.overlay:buf_enter(1)
    w.overlay:buf_enter(2)
    local ov1, ov2, draws = w.last(1).ov, w.last(2).ov, #w.draws
    w.labels = false
    w.overlay:labels_changed()
    eq(draws + 2, #w.draws)
    eq({ virt_text = false }, w.last(1).opts)
    eq({ virt_text = false }, w.last(2).opts)
    eq(ov1, w.last(1).ov)
    eq(ov2, w.last(2).ov)
    w.labels = true
    w.overlay:labels_changed()
    eq({ virt_text = true }, w.last(1).opts)
    eq({ virt_text = true }, w.last(2).opts)
    eq(6, #w.calls)
  end)

  it("FR-005: labels_changed leaves a left buffer and one with nothing loaded alone", function()
    local w = world()
    w.buffers[2] = { path = nil, lines = { "" }, changedtick = 1 }
    w.overlay:buf_enter(1)
    w.overlay:buf_enter(2)
    w.overlay:buf_leave(1)
    local draws, clears = #w.draws, #w.clears
    w.overlay:labels_changed()
    eq(draws, #w.draws)
    eq(clears, #w.clears)
  end)

  it("FR-005: every draw reads the labels port, never a copy of config.virt_text", function()
    local w = world({ config = { virt_text = true }, labels = false })
    w.overlay:buf_enter(1)
    eq({ virt_text = false }, w.last(1).opts)
    w.labels = true -- flipped by the wiring while this Overlay was not told
    w.edit(1, 0, 0, { "-- x" })
    w.overlay:buf_changed(1)
    eq({ virt_text = true }, w.last(1).opts)
    w.labels = false
    w.refresh(w.state)
    eq({ virt_text = false }, w.last(1).opts)
  end)

  it("FR-005: with virt_text = false the seeded labels start hidden", function()
    local w = world({ config = { virt_text = false } })
    w.overlay:buf_enter(1)
    eq({ virt_text = false }, w.last(1).opts)
  end)

  it("FR-005: the Overlay keeps no labels toggle of its own", function()
    eq(nil, world().overlay.toggle_virt_text)
  end)
end)

-- Status, lines and models ---------------------------------------------------------------------------------

describe("overlay: status", function()
  it("FR-012: counts the PRs touching the buffer's file", function()
    local w = world()
    w.overlay:buf_enter(1)
    eq("⎇ 3 PRs", w.overlay:status(1))
  end)

  it("FR-012: a buffer not loaded, or no PR touching it, reads empty", function()
    local w = world({ state = fresh({ pr(9, { files = { { path = "src/other.lua", additions = 1, deletions = 0 } } }) }) })
    eq("", w.overlay:status(1))
    w.overlay:buf_enter(1)
    eq("", w.overlay:status(1))
  end)
end)

describe("overlay: prs_at", function()
  it("answers the PRs marking the line, in mark order, and none on an untouched line", function()
    local both = pr(4, { title = "also five" })
    local w = world({
      state = fresh({ PR1, both }),
      answers = { [1] = ANSWERS[1], [4] = pr_hunks({ modify(5, { "FIVE" }) }) },
    })
    w.overlay:buf_enter(1)
    eq({ 1, 4 }, numbers(w.overlay:prs_at(1, 5)))
    eq({ 1 }, numbers(w.overlay:prs_at(1, 6)))
    eq({}, w.overlay:prs_at(1, 7))
    eq({}, w.overlay:prs_at(2, 5), "a buffer never entered")
  end)
end)

describe("overlay: peek", function()
  it("AS-012: titles the PR with its author and age and diffs its version against the current lines", function()
    local w = world()
    w.overlay:buf_enter(1)
    eq({
      pr = PR1,
      index = 1,
      count = 1,
      title = "#1 refactor a · user1 · 2d ago",
      diff = { "@@ -5,2 +5,2 @@", "-line 5", "-line 6", "+LINE 5", "+LINE 6" },
      url = "https://github.com/acme/widgets/pull/1",
      line = 6,
    }, w.overlay:peek(1, 6, 1))
  end)

  it("AS-012: diffs against an unsaved rewrite of the lines, not the committed ones", function()
    local w = world({ state = fresh({ PR1 }) })
    w.overlay:buf_enter(1)
    w.edit(1, 0, 0, { "-- top" })
    w.edit(1, 5, 7, { "mine 5", "LINE 6" })
    w.overlay:buf_changed(1)
    local p = assert(w.overlay:peek(1, 6, 1))
    eq({ "@@ -6,1 +5,1 @@", "-mine 5", "+LINE 5" }, p.diff)
    eq(5, p.line)
  end)

  it("AS-012: an insertion, a deletion and a trailing addition each get their own hunk, numbered past a local edit", function()
    local rewrite = {
      old_start = 5,
      old_count = 5,
      new_start = 5,
      new_count = 6,
      old_lines = vim.list_slice(BASE, 5, 9),
      new_lines = { "line 5", "NEW", "line 6", "line 8", "line 9", "TAIL" },
    }
    local w = world({ state = fresh({ PR1 }), answers = { [1] = pr_hunks({ rewrite }) } })
    w.overlay:buf_enter(1)
    w.edit(1, 0, 0, { "-- top" })
    w.overlay:buf_changed(1)
    local p = assert(w.overlay:peek(1, 6, 1))
    eq({ "@@ -6,0 +6,1 @@", "+NEW", "@@ -8,1 +7,0 @@", "-line 7", "@@ -10,0 +10,1 @@", "+TAIL" }, p.diff)
    eq(5, p.line)
  end)

  it("AS-012: an addition shows its added lines after the line it follows", function()
    local w = world()
    w.overlay:buf_enter(1)
    local p = assert(w.overlay:peek(1, 10, 1))
    eq(PR2, p.pr)
    eq({ "@@ -10,0 +11,3 @@", "+new a", "+new b", "+new c" }, p.diff)
    eq(11, p.line)
  end)

  it("AS-013: two PRs on a line are peeked as 1 of 2 and 2 of 2; past the last there is none", function()
    local both = pr(4, { title = "also five", author = { kind = "unknown" } })
    local w = world({
      state = fresh({ PR1, both }),
      answers = { [1] = ANSWERS[1], [4] = pr_hunks({ modify(5, { "FIVE" }) }) },
    })
    w.overlay:buf_enter(1)
    local first, second = assert(w.overlay:peek(1, 5, 1)), assert(w.overlay:peek(1, 5, 2))
    eq({ 1, 1, 2 }, { first.pr.number, first.index, first.count })
    eq({ 4, 2, 2 }, { second.pr.number, second.index, second.count })
    eq("#4 also five · unknown · 2d ago", second.title)
    eq({ "@@ -5,1 +5,1 @@", "-line 5", "+FIVE" }, second.diff)
    eq(nil, w.overlay:peek(1, 5, 3))
  end)

  it("law: the peek's diff applied to the lines the PR marks gives the PR's version", function()
    local pool = { "line 4", "line 5", "line 6", "line 7", "LINE 5", "LINE 6", "x", "y" }
    property(function(rand)
      local replacement = {}
      for k = 1, rand(0, 4) do
        replacement[k] = pool[rand(1, #pool)]
      end
      return { replacement = replacement }
    end, function(case)
      local w = world({ state = fresh({ PR1 }) })
      w.overlay:buf_enter(1)
      w.edit(1, 4, 6, case.replacement)
      w.overlay:buf_changed(1)
      local lines = w.buffers[1].lines
      local marked = vim.tbl_map(function(m)
        return m.line
      end, w.last(1).ov.marks)
      local first, last = marked[1], marked[#marked]
      local p = assert(w.overlay:peek(1, first, 1))
      local out, at, i = {}, first, 1
      while i <= #p.diff do
        local a, n = p.diff[i]:match("^@@ %-(%d+),(%d+) ")
        a, n = tonumber(a), tonumber(n)
        local from = n == 0 and a + 1 or a
        while at < from do
          out[#out + 1], at = lines[at], at + 1
        end
        at, i = at + n, i + 1
        while i <= #p.diff and not p.diff[i]:find("^@@") do
          if p.diff[i]:sub(1, 1) == "+" then
            out[#out + 1] = p.diff[i]:sub(2)
          end
          i = i + 1
        end
      end
      while at <= last do
        out[#out + 1], at = lines[at], at + 1
      end
      eq({ "LINE 5", "LINE 6" }, out)
    end)
  end)

  it("AS-012: the title's age is read from the ports' clock when peeked, not when loaded", function()
    local w = world({ state = fresh({ PR1 }) })
    w.overlay:buf_enter(1)
    w.now = UPDATED + 90
    eq("#1 refactor a · user1 · 1m ago", assert(w.overlay:peek(1, 5, 1)).title)
    w.now = UPDATED + 7200
    eq("#1 refactor a · user1 · 2h ago", assert(w.overlay:peek(1, 5, 1)).title)
  end)

  it("FR-011: a line no PR touches, or a buffer not loaded, has no peek", function()
    local w = world()
    w.overlay:buf_enter(1)
    eq(nil, w.overlay:peek(1, 7, 1))
    eq(nil, w.overlay:peek(2, 5, 1))
  end)
end)

describe("overlay: touching", function()
  it("AS-014: one entry per touching PR with title, author, age and this file's counts, previews precomputed", function()
    local w = world()
    w.overlay:buf_enter(1)
    eq({
      {
        pr = PR1,
        text = "#1 refactor a · user1 · 2d ago · +2 −2",
        preview = { "@@ -5,2 +5,2 @@", "-line 5", "-line 6", "+LINE 5", "+LINE 6" },
      },
      {
        pr = PR2,
        text = "#2 adds b · user2 · 2d ago · +3 −0",
        preview = { "@@ -10,0 +11,3 @@", "+new a", "+new b", "+new c" },
      },
      {
        pr = PR3,
        text = "#3 wip · user3 · 2d ago · +1 −1",
        preview = { "@@ -15,1 +15,1 @@", "-line 15", "+LINE 15" },
      },
    }, w.overlay:touching(1))
  end)

  it("AS-014: a PR whose list does not name the file counts this file's hunks; a buffer not loaded has none", function()
    local truncated = pr(4, { files = {}, files_truncated = true })
    local w = world({ state = fresh({ truncated }), answers = { [4] = pr_hunks({ modify(2, { "LINE 2" }), addition(8, { "x" }) }) } })
    eq({}, w.overlay:touching(1))
    w.overlay:buf_enter(1)
    eq({ "#4 title 4 · user4 · 2d ago · +2 −1" }, vim.tbl_map(function(e)
      return e.text
    end, w.overlay:touching(1)))
  end)

  it("ages read just now, minutes, hours and days", function()
    local w = world({ state = fresh({ PR1 }) })
    w.overlay:buf_enter(1)
    for _, case in ipairs({ { 30, "just now" }, { 5 * 60, "5m ago" }, { 3 * 3600, "3h ago" }, { 4 * 86400, "4d ago" } }) do
      w.now = UPDATED + case[1]
      eq("#1 refactor a · user1 · " .. case[2] .. " · +2 −2", w.overlay:touching(1)[1].text)
    end
  end)
end)

describe("overlay knowledge: what finding no PR means", function()
  it("is read, with the index and no PR unread, once every PR's hunks answered", function()
    local w = world()
    w.overlay:buf_enter(1)
    eq({ kind = "read", index = w.state, unread = {} }, w.overlay:knowledge(1))
  end)

  it("is not_read before the first index and while hunks load, on the first load and on a refresh", function()
    local w = world({ state = { kind = "empty" } })
    w.overlay:buf_enter(1)
    eq({ kind = "not_read" }, w.overlay:knowledge(1), "no index yet")
    w.hold = true
    w.refresh(fresh({ PR1 }))
    eq({ kind = "not_read" }, w.overlay:knowledge(1), "the first load")
    w.release()
    eq("read", w.overlay:knowledge(1).kind)
    w.refresh(fresh({ PR1, PR2 }))
    eq({ kind = "not_read" }, w.overlay:knowledge(1), "a PR new to the index is still loading")
    eq({ 1 }, pr_numbers(w.overlay:touching(1)), "what is loaded still answers")
    w.release()
    eq("read", w.overlay:knowledge(1).kind)
  end)

  it("names each PR whose hunks could not be read, though marks of an earlier load stay for it, until it is read", function()
    local w = world({ answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = FAILED }) })
    w.overlay:buf_enter(1)
    local unread = { { pr = 2, error = FAILED.error } }
    eq({ kind = "read", index = w.state, unread = unread }, w.overlay:knowledge(1), "left out")
    w.overlay:buf_changed(1)
    eq(unread, w.overlay:knowledge(1).unread, "an edit reads nothing again")
    w.answers = ANSWERS
    w.refresh(fresh({ PR1, PR2, PR3 }))
    eq({}, w.overlay:knowledge(1).unread)
    w.answers = vim.tbl_extend("force", {}, ANSWERS, { [2] = FAILED })
    w.refresh(fresh({ PR1, PR2, PR3 }))
    eq(unread, w.overlay:knowledge(1).unread, "its earlier marks stay")
  end)

  it("is no_index while the index fails and off when the overlay is, each with why", function()
    local why = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "network" }
    local w = world({ state = { kind = "failing", tried_at = NOW, error = why } })
    w.overlay:buf_enter(1)
    eq({ kind = "no_index", error = why }, w.overlay:knowledge(1))
    w.refresh({ kind = "off", reason = { kind = "gh_missing" } })
    eq({ kind = "off", reason = { kind = "gh_missing" } }, w.overlay:knowledge(1))
  end)

  it("is no_file for a buffer that is no repository file, and not_read for one that became another file since its load", function()
    local w = world({ path = false })
    w.overlay:buf_enter(1)
    eq({ kind = "no_file" }, w.overlay:knowledge(1))
    local renamed = world()
    renamed.overlay:buf_enter(1)
    renamed.buffers[1].path = "src/other.lua"
    eq({ kind = "not_read" }, renamed.overlay:knowledge(1), "the loaded hunks are another file's")
  end)

  it("a load that ends in a defect leaves nothing loading for good", function()
    local w = world()
    w.overlay:buf_enter(1)
    local surfaced = {}
    local async = require("lookout.async")
    require("support.patch").with_patched(require("support.patch").field(async, "surface", function(msg)
      surfaced[#surfaced + 1] = msg
    end), function()
      w.answers = { [1] = ok({}) } -- hunks without a diff: a port's defect
      w.refresh(fresh({ PR1 }))
    end)
    eq(1, #surfaced, vim.inspect(surfaced))
    eq("read", w.overlay:knowledge(1).kind, "what the load before it knew")
  end)
end)
