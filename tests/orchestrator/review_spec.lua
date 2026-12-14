-- Review (AD-20, AD-24, AD-25; FR-030, FR-033, FR-035, FR-036, FR-037, FR-038, FR-039, FR-040, FR-063,
-- FR-064, FR-010): the review tab's orchestrator. Driven through Review.new over in-memory collaborators:
-- a fake ObjectStore whose reads answer from tables (every need recorded), fake Targets, Reviewed,
-- Checkouts, Session, BranchReview and Interdiff, a recording view and key port, and the real
-- ReviewState over an in-memory StorePort. Every fake answers synchronously unless a test holds it, so
-- each call has finished by the time it returns.

local MODULE = "lookout.orchestrator.review"

local config = require("lookout.core.config")
local inline = require("lookout.core.inline")
local need = require("lookout.core.object_need")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local review_state = require("lookout.orchestrator.review_state")
local submit = require("lookout.core.submit")
local target_core = require("lookout.core.target")

local function ok(v)
  return { ok = true, value = v }
end

local function err(e)
  return { ok = false, error = e }
end

---A full object id from a small number.
local function sha(n)
  return ("%040x"):format(n)
end

local MB, BASE, HEAD, LOCAL = sha(0xa), sha(0xb), sha(0xd), sha(0xf)
local C1, C2 = sha(0xe1) .. "", sha(0xe2) .. ""
local BLOB_A, BLOB_B, BLOB_LOCK = sha(0xa1), sha(0xb1), sha(0xc1)
local NOW = 1700000000
local REPO = { host = "github.com", owner = "o", name = "r" }

local function core(overrides)
  return vim.tbl_extend("force", {
    number = 142,
    id = "PR_142",
    title = "Refactor auth",
    body = "Line one\nLine two",
    author = { kind = "user", login = "alice" },
    url = "https://github.com/o/r/pull/142",
    is_draft = false,
    base_ref = "main",
    base_oid = BASE,
    head_ref = "feature/auth",
    head_oid = HEAD,
    viewer_is_author = false,
    checks = "passing",
    updated_at = NOW - 60,
  }, overrides or {})
end

local OPEN = { kind = "open" }
local MERGED = { kind = "merged", merged_by = { kind = "user", login = "bob" }, merged_at = NOW - 3600 }
local CLOSED = { kind = "closed", closed_by = { kind = "user", login = "carol" }, closed_at = NOW - 7200 }

---The events a reviewer who is not the author may submit on `target`.
local function events_of(target)
  return vim.tbl_map(function(p)
    return p.event
  end, submit.allowed_events(target, "dave"))
end

local function pr_target(state, overrides)
  return target_core.of_detail({ core = core(overrides), state = state or OPEN })
end

local function key(a, b)
  return a .. ".." .. (b or "worktree")
end

local function short(s)
  return s:sub(1, 7)
end

-- Fakes --------------------------------------------------------------------------------------------------

---Holds a fake's answer while `holding[name]` is set; release() answers every held one, in order.
local function gate()
  local g = { holding = {}, held = {} }
  function g.run(name, answer)
    if g.holding[name] then
      g.held[#g.held + 1] = answer
    else
      answer()
    end
  end
  function g.release()
    g.holding = {}
    local held = g.held
    g.held = {}
    for _, a in ipairs(held) do
      a()
    end
  end
  return g
end

local function fake_objects(g)
  local o = {
    needs = {}, ---@type lookout.ObjectNeed[]
    read_objects_needs = {},
    pins = {},
    unpins = {},
    files = {}, -- sha -> path -> lines
    changes = {}, -- "base..head" -> FileChange[]
    diffs = {}, -- "base..head" -> FileDiff[]
    logs = {}, -- range -> LogCommit[]
    bases = {}, -- "a..b" -> sha
    counts = {}, -- "a..b" -> integer
    attrs = {}, -- path -> boolean
    asked = {}, -- "<method> <args>" per read
    diff_files_error = nil, -- an Error every diff_files answers, when set
  }
  function o:reads(n)
    o.needs[#o.needs + 1] = n
    local reads = {}
    function reads.merge_base(a, b, cb)
      o.asked[#o.asked + 1] = "merge_base " .. key(a, b)
      cb(ok(o.bases[key(a, b)]))
    end
    function reads.diff_files(base, head, cb)
      o.asked[#o.asked + 1] = "diff_files " .. key(base, head)
      g.run("diff_files", function()
        if o.diff_files_error then
          return cb(err(o.diff_files_error))
        end
        cb(ok(o.changes[key(base, head)] or {}))
      end)
    end
    function reads.diff(base, head, paths, context, cb)
      o.asked[#o.asked + 1] = ("diff %s %s -U%d"):format(key(base, head), table.concat(paths, ","), context)
      local all = o.diffs[key(base, head)] or {}
      if #paths == 0 then
        return cb(ok(all))
      end
      cb(ok(vim.tbl_filter(function(d)
        return vim.list_contains(paths, d.path)
      end, all)))
    end
    function reads.log(range, _, cb)
      o.asked[#o.asked + 1] = "log " .. range
      cb(ok(o.logs[range] or {}))
    end
    function reads.show(rev, path, cb)
      o.asked[#o.asked + 1] = ("show %s:%s"):format(rev, path)
      g.run("show", function()
        local lines = (o.files[rev] or {})[path]
        if lines then
          return cb(ok(lines))
        end
        cb(err({ kind = "local_failed", op = "show", detail = ("%s has no %s"):format(rev, path) }))
      end)
    end
    function reads.check_attr(_, paths, cb)
      local out = {}
      for _, p in ipairs(paths) do
        out[p] = o.attrs[p]
      end
      cb(ok(out))
    end
    function reads.rev_list_count(a, b, cb)
      cb(ok(o.counts[key(a, b)] or 0))
    end
    function reads.is_ancestor(_, _, cb)
      cb(ok(true))
    end
    return reads
  end
  function o:read_objects(n, read, cb)
    o.read_objects_needs[#o.read_objects_needs + 1] = n
    read(cb)
  end
  function o:pin(n)
    o.pins[#o.pins + 1] = n
  end
  function o:unpin(n)
    o.unpins[#o.unpins + 1] = n
  end
  function o:pinned()
    return false
  end
  return o
end

local function fake_targets(objects)
  local t = { requests = {}, answers = {} }
  function t:resolve(request, cb)
    t.requests[#t.requests + 1] = request
    local a = t.answers[#t.requests] or t.answers.default
    if a.ok and a.value.pr then
      objects:pin(need.pr(a.value.pr.number))
    end
    cb(a)
  end
  return t
end

---Reviewed answering `r.ref` for every read and a move for every record; `r.read_answer` and
---`r.record_answer`, when set, answer instead (a failure, a lost compare-and-swap).
local function fake_reviewed(g)
  local r = { ref = { kind = "none" }, reads = {}, records = {} }
  function r:read(pr, head, cb)
    r.reads[#r.reads + 1] = { pr, head }
    g.run("reviewed", function()
      cb(r.read_answer or ok(r.ref))
    end)
  end
  function r:record(pr, head, old, cb)
    r.records[#r.records + 1] = { pr = pr, head = head, old = old }
    cb(r.record_answer or ok({ moved = true }))
  end
  return r
end

local function fake_store(g)
  local s = { loads = 0, saves = {} }
  function s.load(k, cb)
    s.loads = s.loads + 1
    if s.fail_load then
      return cb(err(s.fail_load))
    end
    cb(ok({ loaded = { kind = "writable", doc = s.doc or review_doc.empty(k) }, lost = {} }))
  end
  function s.save(_, _, mine, cb)
    s.saves[#s.saves + 1] = mine
    g.run("save", function()
      cb(ok({ doc = mine, conflicts = {}, lost = {} }))
    end)
  end
  return s
end

local function fake_view()
  local v = {
    tabs = {},
    closed = {},
    labels = {},
    panels = {}, -- tab -> last PanelLine[]
    draws = 0,
    log = {}, -- every panel draw ({ what = "panel", lines, cursor }) and file shown ({ what = "file", file }), in order
    shown = {}, -- { tab, file, layout, line }
    gotos = {},
    snapshots = {},
    panel_bufs = {},
    next = 100,
  }
  local function buf()
    v.next = v.next + 1
    return v.next
  end
  function v.open_tab()
    local tab = buf()
    v.tabs[#v.tabs + 1] = tab
    v.panel_bufs[tab] = buf()
    return tab
  end
  function v.close_tab(tab)
    v.closed[#v.closed + 1] = tab
  end
  function v.set_label(tab, label)
    v.labels[tab] = label
  end
  function v.draw_panel(tab, lines, cursor)
    v.draws = v.draws + 1
    v.panels[tab] = lines
    v.log[#v.log + 1] = { what = "panel", tab = tab, lines = lines, cursor = cursor }
  end
  function v.panel_buf(tab)
    return v.panel_bufs[tab]
  end
  function v.show_file(tab, file, layout, line)
    if v.refuse then
      error(v.refuse, 0)
    end
    v.shown[#v.shown + 1] = { tab = tab, file = file, layout = layout, line = line }
    v.log[#v.log + 1] = { what = "file", tab = tab, file = file }
    return { head = buf(), base = layout == "split" and buf() or nil }
  end
  function v.cursor()
    return v.cursor_at
  end
  function v.goto_worktree(abs, line)
    v.gotos[#v.gotos + 1] = { abs = abs, line = line }
  end
  function v.snapshot(_, bufnr)
    return v.snapshots[bufnr]
  end
  return v
end

local function fake_keys()
  local k = { handlers = {}, attached = {}, detached = {} }
  function k.register(id, handler)
    k.handlers[id] = handler
  end
  function k.attach(tab, bufnr, kind)
    k.attached[#k.attached + 1] = { tab = tab, bufnr = bufnr, kind = kind }
  end
  function k.detach(tab, bufnr)
    k.detached[#k.detached + 1] = { tab = tab, bufnr = bufnr }
  end
  function k.help() end
  return k
end

---A PR #142 world: merge base MB, head HEAD; src/a.lua modified, src/b.lua added, yarn.lock modified
---(a lockfile: generated); two commits C1, C2.
local function world()
  local g = gate()
  local w = { g = g, notes = {}, urls = {}, picks = {}, keys_asked = {}, states = {}, refreshes = {} }
  w.objects = fake_objects(g)
  w.targets = fake_targets(w.objects)
  w.targets.answers.default = ok(pr_target())
  w.reviewed = fake_reviewed(g)
  w.store = fake_store(g)
  w.view = fake_view()
  w.keys = fake_keys()
  w.head = { kind = "branch", name = "main", oid = sha(0x1) }
  w.worktrees = {}
  w.index = { kind = "empty" }
  w.created = {}
  w.released = {}
  w.branch_calls = {}
  w.interdiff_calls = {}

  local o = w.objects
  o.bases[key(BASE, HEAD)] = MB
  o.changes[key(MB, HEAD)] = {
    { path = "src/a.lua", status = "M", blob = BLOB_A },
    { path = "src/b.lua", status = "A", blob = BLOB_B },
    { path = "yarn.lock", status = "M", blob = BLOB_LOCK },
  }
  o.diffs[key(MB, HEAD)] = {
    { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "two" }, new_lines = { "TWO" } } } },
    { path = "src/b.lua", status = "A", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 2, old_lines = {}, new_lines = { "b1", "b2" } } } },
    { path = "yarn.lock", status = "M", binary = false, hunks = { { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "v1" }, new_lines = { "v2" } } } },
  }
  o.files[MB] = { ["src/a.lua"] = { "one", "two", "three" }, ["yarn.lock"] = { "v1" } }
  o.files[HEAD] = { ["src/a.lua"] = { "one", "TWO", "three" }, ["src/b.lua"] = { "b1", "b2" }, ["yarn.lock"] = { "v2" } }
  o.logs[MB .. ".." .. HEAD] = {
    { sha = C2, parents = { C1 }, subject = "second", body = "", author = "alice", at = NOW - 100 },
    { sha = C1, parents = { MB }, subject = "first", body = "", author = "alice", at = NOW - 200 },
  }
  -- narrowing to C2: its own diff from C1
  o.changes[key(C1, C2)] = { { path = "src/a.lua", status = "M", blob = BLOB_A } }
  o.diffs[key(C1, C2)] = { o.diffs[key(MB, HEAD)][1] }
  o.files[C1] = { ["src/a.lua"] = { "one", "two", "three" } }
  o.files[C2] = { ["src/a.lua"] = { "one", "TWO", "three" } }

  w.session = {}
  function w.session:facts()
    return {
      toplevel = "/repo",
      common_dir = "/repo/.git",
      head = w.head,
      remotes = {},
      remote_heads = {},
      github = { reason = "origin", repo = REPO, fetch = { kind = "remote", remote = "origin" } },
      default_branch = "main",
    }
  end
  function w.session:index_state()
    return w.index
  end
  function w.session:refresh(reason, cb)
    w.refreshes[#w.refreshes + 1] = reason
    if cb then
      cb(w.refresh_answer or ok(w.index))
    end
  end

  w.checkouts = {}
  function w.checkouts:create(pr, head, cb)
    w.created[#w.created + 1] = { pr = pr, head = head }
    cb(w.create_answer or ok({ root = "/common/lookout/worktrees/r-142" }))
  end
  function w.checkouts:release(pr, cb)
    w.released[#w.released + 1] = pr
    cb(ok(nil))
  end
  function w.checkouts:kept_dirty()
    return {}
  end

  w.branch = {}
  function w.branch:on_change(t, snapshot, doc, cb)
    w.branch_calls[#w.branch_calls + 1] = { target = t, snapshot = snapshot, doc = doc }
    cb(w.branch_answer)
  end
  w.interdiff = {}
  function w.interdiff:compute(pr, baseline, head, paths, cb)
    w.interdiff_calls[#w.interdiff_calls + 1] = { pr = pr, baseline = baseline, head = head, paths = paths }
    cb(w.interdiff_answer)
  end

  local revs = 0
  w.deps = {
    session = w.session,
    objects = o,
    targets = w.targets,
    reviewed = w.reviewed,
    states = function(k, token)
      w.keys_asked[#w.keys_asked + 1] = k
      local st = review_state.new(k, {
        store = w.store,
        rev_id = function()
          revs = revs + 1
          return "rev-" .. revs
        end,
        now = function()
          return NOW
        end,
      }, token)
      w.states[#w.states + 1] = st
      return st
    end,
    checkouts = w.checkouts,
    branch = w.branch,
    interdiff = w.interdiff,
  }
  w.git = {
    facts = function(cb)
      cb(ok({ toplevel = "/repo", common_dir = "/repo/.git", head = w.head, remotes = {}, remote_heads = {} }))
    end,
    worktree_list = function(cb)
      cb(ok(w.worktrees))
    end,
    hash_object = function(text, cb)
      cb(ok(vim.fn.sha256(text)))
    end,
  }
  w.ports = {
    git = w.git,
    view = w.view,
    picker = {
      pick = function(entries, opts, on_choice)
        w.picks[#w.picks + 1] = { entries = entries, opts = opts }
        if w.choose then
          on_choice(entries[w.choose])
        end
      end,
    },
    keys = w.keys,
    open_url = function(url)
      w.urls[#w.urls + 1] = url
    end,
    notify = function(msg, level)
      w.notes[#w.notes + 1] = { msg = msg, level = level }
    end,
    now = function()
      return NOW
    end,
    config = config.parse({}).value,
  }
  function w.new()
    w.review = require(MODULE).new(w.deps, w.ports)
    return w.review
  end
  return w
end

local function texts(lines)
  return vim.tbl_map(function(l)
    return l.text
  end, lines or {})
end

local function has_line(lines, needle)
  for _, l in ipairs(lines or {}) do
    if l.text:find(needle, 1, true) then
      return true
    end
  end
  return false
end

---The index and line of the first panel line whose action satisfies `pred`.
local function line_where(lines, pred)
  for i, l in ipairs(lines) do
    if pred(l.action) then
      return i, l
    end
  end
  return nil
end

---Opens PR #142 and answers its tab.
local function open_pr(w, at)
  local r = w.review or w.new()
  r:open({ kind = "pr", number = 142 }, at)
  return w.view.tabs[#w.view.tabs]
end

local function last_shown(w)
  return w.view.shown[#w.view.shown]
end

---A branch review's world: topic at LOCAL over merge base MB in /repo, its working tree changing src/a.lua
---as PR #142's head does ("two" → "TWO"). `w.branch_target` is the target `:Review` resolves.
local function branch_world()
  local w = world()
  w.branch_target = { kind = "branch", head = { kind = "branch", name = "topic", oid = LOCAL }, base_branch = "main", merge_base = MB, root = "/repo" }
  w.targets.answers.default = ok(w.branch_target)
  w.objects.changes[key(MB, nil)] = { { path = "src/a.lua", status = "M" } }
  w.objects.diffs[key(MB, nil)] = { w.objects.diffs[key(MB, HEAD)][1] }
  return w
end

---The working-tree buffer the pane last attached.
local function worktree_buf(w)
  local worktree = vim.tbl_filter(function(a)
    return a.kind == "worktree"
  end, w.keys.attached)
  return worktree[#worktree].bufnr
end

---Every keys:attach of `bufnr`, in order.
local function attaches_of(w, bufnr)
  return vim.tbl_filter(function(a)
    return a.bufnr == bufnr
  end, w.keys.attached)
end

local function file_ctx(tab, path)
  return { tab = tab, buf_kind = "panel", line = 1, action = { kind = "file", path = path } }
end

local function panel_ctx(tab)
  return { tab = tab, buf_kind = "panel", line = 1 }
end

-- open ---------------------------------------------------------------------------------------------------

describe("Review:open", function()
  it("resolves the request, loads the review's state, then opens one tab whose panel shows the target", function()
    local w = world()
    local tab = open_pr(w)
    eq({ { kind = "pr", number = 142 } }, w.targets.requests)
    eq({ { kind = "pr", n = 142 } }, w.keys_asked)
    eq(1, w.store.loads)
    eq(1, #w.view.tabs)
    local lines = texts(w.view.panels[tab])
    eq("#142 Refactor auth", lines[1])
    eq("alice → main · ✓ checks · snapshot", lines[2])
    eq("#142 · 0/3 · 0 drafts", w.view.labels[tab])
    eq({}, w.notes)
  end)

  it("returns at once while the target resolves, and opens the tab when it answers", function()
    local w = world()
    local held
    w.targets.resolve = function(_, _, cb)
      held = cb
    end
    w.new():open({ kind = "pr", number = 142 })
    eq(0, #w.view.tabs)
    w.objects:pin(need.pr(142))
    held(ok(pr_target()))
    eq(1, #w.view.tabs)
  end)

  it("reads every object of a PR through objects:reads(need.pr(n))", function()
    local w = world()
    open_pr(w)
    truthy(#w.objects.needs > 0, "objects were read")
    for _, n in ipairs(w.objects.needs) do
      eq(need.pr(142), n)
    end
    truthy(vim.list_contains(w.objects.asked, "merge_base " .. key(BASE, HEAD)), "the merge base of base and head")
    truthy(vim.list_contains(w.objects.asked, "diff_files " .. key(MB, HEAD)), "the files from the merge base")
  end)

  it("lists the files with their counts and collapses the lockfile as generated", function()
    local w = world()
    local tab = open_pr(w)
    local lines = w.view.panels[tab]
    truthy(has_line(lines, "M src/a.lua  +1 −1"), vim.inspect(texts(lines)))
    truthy(has_line(lines, "A src/b.lua  +2"), vim.inspect(texts(lines)))
    truthy(has_line(lines, "▸ 1 generated (yarn.lock) collapsed"), vim.inspect(texts(lines)))
  end)

  it("marks a file the repository's check-attr calls generated", function()
    local w = world()
    w.objects.attrs["src/b.lua"] = true
    w.objects.attrs["yarn.lock"] = false
    local tab = open_pr(w)
    truthy(has_line(w.view.panels[tab], "▸ 1 generated (src/b.lua) collapsed"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("shows the first file in panel order inline: an object buffer of the head over the merge base's lines", function()
    local w = world()
    local tab = open_pr(w)
    local s = last_shown(w)
    eq(tab, s.tab)
    eq("inline", s.layout)
    eq({
      kind = "object",
      path = "src/a.lua",
      sha = HEAD,
      lines = { "one", "TWO", "three" },
      base_lines = { "one", "two", "three" },
      render = inline.render({ "one", "two", "three" }, { "one", "TWO", "three" }),
    }, s.file)
  end)

  it("opens at the requested path and line", function()
    local w = world()
    open_pr(w, { path = "src/b.lua", line = 2 })
    local s = last_shown(w)
    eq("src/b.lua", s.file.path)
    eq({}, s.file.base_lines)
    eq(2, s.line)
  end)

  it("shows the first file before the panel draws: the panel appears with the file already in the pane", function()
    local w = world()
    w.g.holding.show = true
    local tab = open_pr(w)
    eq(nil, w.view.panels[tab], "no panel while the first file is read")
    eq(0, #w.view.shown)
    w.g.release()
    eq({ "file", "panel" }, { w.view.log[1].what, w.view.log[2].what })
    eq("src/a.lua", w.view.log[1].file.path)
    truthy(has_line(w.view.panels[tab], "src/a.lua"), "the panel lists the files")
  end)

  it("shows the requested file before the panel draws, and a branch review's first file too", function()
    local w = world()
    open_pr(w, { path = "src/b.lua", line = 2 })
    eq({ "file", "panel" }, { w.view.log[1].what, w.view.log[2].what })
    eq("src/b.lua", w.view.log[1].file.path)
    local b = branch_world()
    b.new():open({ kind = "default" })
    eq({ "file", "panel" }, { b.view.log[1].what, b.view.log[2].what })
    eq("worktree", b.view.log[1].file.kind)
  end)

  it("a first file that cannot be read is said once and the panel still draws", function()
    local w = world()
    w.objects.files[HEAD]["src/a.lua"] = nil
    local tab = open_pr(w)
    eq(1, #w.notes)
    eq(0, #w.view.shown)
    truthy(has_line(w.view.panels[tab], "M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("draws the panel only once the target's files are read: it never shows a count it has not read", function()
    local w = world()
    w.g.holding.diff_files = true
    local tab = open_pr(w)
    eq(1, #w.view.tabs)
    w.review:reload_state(tab) -- a document change while the files are still read
    eq(2, w.store.loads)
    eq({}, w.view.log, "nothing drawn before the files are read")
    w.g.release()
    local first = vim.iter(w.view.log):find(function(d)
      return d.what == "panel"
    end)
    truthy(has_line(first.lines, "Files  0/3 viewed"), vim.inspect(texts(first.lines)))
    truthy(has_line(first.lines, "M src/a.lua"), vim.inspect(texts(first.lines)))
  end)

  it("files that cannot be read leave the panel's header alone, and say why once", function()
    local w = world()
    local e = { kind = "local_failed", op = "diff", detail = "bad object" }
    w.objects.diff_files_error = e
    local tab = open_pr(w)
    eq({ "#142 Refactor auth", "alice → main · ✓ checks · snapshot" }, texts(w.view.panels[tab]))
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
    eq(0, #w.view.shown)
    w.review:reload_state(tab)
    eq({ "#142 Refactor auth", "alice → main · ✓ checks · snapshot" }, texts(w.view.panels[tab]), "a redraw keeps to the header")
  end)

  it("attaches the panel and the shown file to the tab's keys", function()
    local w = world()
    local tab = open_pr(w)
    truthy(vim.list_contains(vim.tbl_map(vim.inspect, w.keys.attached), vim.inspect({ tab = tab, bufnr = w.view.panel_bufs[tab], kind = "panel" })), vim.inspect(w.keys.attached))
    eq({ "object", "panel" }, vim.tbl_map(function(a)
      return a.kind
    end, w.keys.attached), "the shown file first: it is in the pane before the panel draws")
  end)

  it("an unresolvable request opens no tab and says why once", function()
    local w = world()
    w.targets.answers.default = err({ kind = "pr_not_found", number = 99999 })
    w.new():open({ kind = "pr", number = 99999 })
    eq(0, #w.view.tabs)
    eq(0, w.store.loads)
    eq({ { msg = result.describe({ kind = "pr_not_found", number = 99999 }), level = vim.log.levels.ERROR } }, w.notes)
  end)

  it("a state that fails to load opens no tab, says why once and releases the PR's pin", function()
    local w = world()
    local e = { kind = "local_failed", op = "store.load", detail = "the lock is held" }
    w.store.fail_load = e
    open_pr(w)
    eq(0, #w.view.tabs)
    eq({ need.pr(142) }, w.objects.unpins)
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
  end)

  it("a tab Neovim refuses to open releases the pin and says why once", function()
    local w = world()
    w.view.open_tab = function()
      error("E36: Not enough room", 0)
    end
    open_pr(w)
    eq({ need.pr(142) }, w.objects.unpins)
    eq(1, #w.notes)
    truthy(w.notes[1].msg:find("Not enough room", 1, true), w.notes[1].msg)
  end)

  it("hands on_open subscribers the tab's handle, whose token turns false when the tab closes", function()
    local w = world()
    local handles = {}
    w.new():on_open(function(h)
      handles[#handles + 1] = h
    end)
    local tab = open_pr(w)
    eq(1, #handles)
    local h = handles[1]
    eq(tab, h.tab)
    eq("open_pr", h.target.kind)
    truthy(h.state == w.states[1], "the tab's ReviewState")
    eq(true, h.current())
    truthy(h == w.review:handle(tab), "handle(tab) answers the same handle")
    w.review:close(tab)
    eq(false, h.current())
    eq(nil, w.review:handle(tab))
  end)

  it("an unsubscribed on_open subscriber is not called", function()
    local w = world()
    local calls = 0
    local off = w.new():on_open(function()
      calls = calls + 1
    end)
    off()
    open_pr(w)
    eq(0, calls)
  end)

  it("an open PR reads its reviewed head at the loaded head and shows the ↻ line when it is behind", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }
    local tab = open_pr(w)
    eq({ { 142, HEAD } }, w.reviewed.reads)
    truthy(has_line(w.view.panels[tab], "↻ 2 commits since your last look [i]"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("places drafts written at an older head through the drift to the loaded one: kept lines pending, changed ones outdated", function()
    local w = world()
    local function draft(id, line, code)
      return { kind = "line", id = id, path = "src/a.lua", side = "RIGHT", commit = C1, line = line, snapshot = { code }, body = id .. " body" }
    end
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_draft", draft = draft("kept", 3, "three") },
      { kind = "put_draft", draft = draft("gone", 2, "two") },
    }, { now = NOW, rev_ids = { "r1", "r2" } })
    local tab = open_pr(w)
    local lines = w.view.panels[tab]
    truthy(has_line(lines, "src/a.lua:3  kept body"), vim.inspect(texts(lines)))
    truthy(has_line(lines, "Outdated  1"), vim.inspect(texts(lines)))
    truthy(vim.list_contains(w.objects.asked, ("show %s:src/a.lua"):format(C1)), "the draft's file at its commit")
    local older = need.pr_oids(142, { C1 }).value
    truthy(vim.iter(w.objects.needs):any(function(n)
      return vim.deep_equal(n, older)
    end), "the older head is read through need.pr_oids, so a missing commit is fetched")
  end)

  it("a placement while a drift read is out joins that read: each drift is read once, and both placements see it", function()
    local w = world()
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_draft", draft = { kind = "line", id = "kept", path = "src/a.lua", side = "RIGHT", commit = C1, line = 3, snapshot = { "three" }, body = "kept body" } },
    }, { now = NOW, rev_ids = { "r1" } })
    local function drift_reads()
      return #vim.tbl_filter(function(a)
        return a == ("show %s:src/a.lua"):format(C1)
      end, w.objects.asked)
    end
    w.g.holding.show = true
    local tab = open_pr(w)
    eq(1, drift_reads(), "the open's placement started the read")
    w.review:reload_state(tab) -- a document change while the read is out places again
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(1, drift_reads(), "the later placements joined it")
    w.g.release()
    await(function()
      return w.view.panels[tab] ~= nil and has_line(w.view.panels[tab], "src/a.lua:3  kept body")
    end, nil, "placed through the one read")
    eq(1, drift_reads())
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(1, drift_reads(), "a read drift is kept for the span's life")
    eq({}, w.notes)
  end)

  it("FR-053: a draft whose stored lines lie past the file at its commit, or whose commit cannot be read, is placed outdated, never raised", function()
    local w = world()
    local C9 = sha(0xe9)
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_draft", draft = { kind = "line", id = "past", path = "src/a.lua", side = "RIGHT", commit = C1, line = 7, snapshot = { "seven" }, body = "past body" } },
      { kind = "put_draft", draft = { kind = "line", id = "lost", path = "src/a.lua", side = "RIGHT", commit = C9, line = 1, snapshot = { "one" }, body = "lost body" } },
      { kind = "put_draft", draft = { kind = "line", id = "here", path = "src/a.lua", side = "RIGHT", commit = HEAD, line = 2, snapshot = { "TWO" }, body = "here body" } },
    }, { now = NOW, rev_ids = { "r1", "r2", "r3" } })
    local tab = open_pr(w)
    local lines = w.view.panels[tab]
    truthy(has_line(lines, "Outdated  2"), vim.inspect(texts(lines)))
    truthy(has_line(lines, "src/a.lua:2  here body"), vim.inspect(texts(lines)))
  end)

  it("a LEFT-side draft in a review that is no PR is placed outdated: there is no PR base to read its drift from", function()
    local w = world()
    w.targets.answers.default = ok({ kind = "commit", sha = C2, parent = C1, subject = "second", message = "second", author = "alice" })
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "commit", sha = C2 }), {
      { kind = "put_draft", draft = { kind = "line", id = "left", path = "src/a.lua", side = "LEFT", commit = C1, line = 2, snapshot = { "two" }, body = "left body" } },
    }, { now = NOW, rev_ids = { "r1" } })
    w.new():open({ kind = "commit", rev = { kind = "full", sha = C2 } })
    local tab = w.view.tabs[1]
    truthy(has_line(w.view.panels[tab], "Outdated  1"), vim.inspect(texts(w.view.panels[tab])))
    eq("src/a.lua", last_shown(w).file.path, "the first file still opens")
    eq({}, w.notes)
  end)

  it("a note whose drift cannot be read is placed outdated and said once at WARN, naming its path, commit and why; R reads it again", function()
    local w = world()
    local C9 = sha(0xe9)
    w.targets.answers.default = ok({ kind = "commit", sha = C2, parent = C1, subject = "second", message = "second", author = "alice" })
    local function note(id, path)
      return { kind = "lines", id = id, path = path, rev = { kind = "commit", sha = C9 }, range = { first = 1, last = 1 }, snapshot = { "one" }, body = id .. " body" }
    end
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "commit", sha = C2 }), {
      { kind = "put_note", note = note("n1", "src/a.lua") },
      { kind = "put_note", note = note("n2", "src/a.lua") },
    }, { now = NOW, rev_ids = { "r1", "r2" } })
    w.new():open({ kind = "commit", rev = { kind = "full", sha = C2 } })
    local tab = w.view.tabs[1]
    eq(1, #w.notes, "one drift key, one line: " .. vim.inspect(w.notes))
    eq(vim.log.levels.WARN, w.notes[1].level)
    local msg = w.notes[1].msg
    truthy(msg:find("notes on src/a.lua written at " .. short(C9) .. " are outdated", 1, true), msg)
    truthy(msg:find(C9 .. " has no src/a.lua", 1, true), "names why: " .. msg)
    truthy(msg:find("R reads it again", 1, true), msg)

    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(1, #w.notes, "a document change places the notes again but says nothing again: " .. vim.inspect(w.notes))

    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    await(function()
      return #w.notes == 2
    end, nil, "R reads the drift again and says it again")
    eq(msg, w.notes[2].msg)
  end)

  it("R on a PR reads an unreadable drift again once: its reload of the PR reads it, and the state's reload that ends R does not read it a second time", function()
    local w = world()
    local C9 = sha(0xe9)
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_note", note = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "commit", sha = C9 }, range = { first = 1, last = 1 }, snapshot = { "one" }, body = "n1 body" } },
    }, { now = NOW, rev_ids = { "r1" } })
    local function drift_reads()
      return #vim.tbl_filter(function(a)
        return a == ("show %s:src/a.lua"):format(C9)
      end, w.objects.asked)
    end
    local tab = open_pr(w)
    eq(1, drift_reads())
    eq(1, #w.notes, vim.inspect(w.notes))
    local NEW = sha(0x77) -- a pushed head: R reloads the PR as a new span, then the state
    w.objects.bases[key(BASE, NEW)] = MB
    w.objects.changes[key(MB, NEW)] = { { path = "src/a.lua", status = "M", blob = sha(0xa2) } }
    w.objects.files[NEW] = { ["src/a.lua"] = { "one", "TWO" } }
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
    local loads = w.store.loads
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    await(function()
      return w.store.loads > loads and #w.notes >= 2
    end, nil, "R reloaded the state and said the failure again")
    truthy(has_line(w.view.panels[tab], "M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
    eq(2, drift_reads(), "one read for the R")
    eq({ w.notes[1].msg, w.notes[1].msg }, vim.tbl_map(function(n)
      return n.msg
    end, w.notes), "said once for the R")
    w.review:reload_state(tab) -- FocusGained
    await(function()
      return #w.notes == 3
    end, nil, "a FocusGained reload reads it again")
    eq(3, drift_reads(), "one read for the FocusGained reload")
  end)

  it("a draft whose drift cannot be read says nothing here: it is Comments' to say", function()
    local w = world()
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_draft", draft = { kind = "line", id = "lost", path = "src/a.lua", side = "RIGHT", commit = sha(0xe9), line = 1, snapshot = { "one" }, body = "lost body" } },
    }, { now = NOW, rev_ids = { "r1" } })
    local tab = open_pr(w)
    truthy(has_line(w.view.panels[tab], "Outdated  1"), vim.inspect(texts(w.view.panels[tab])))
    eq({}, w.notes)
  end)

  it("a reviewed-head read that fails still draws the panel without the ↻ line, and says why once", function()
    local w = world()
    local failed = { kind = "local_failed", op = "read_ref", detail = "cannot read refs/lookout/reviewed/142" }
    w.reviewed.read_answer = err(failed)
    local tab = open_pr(w)
    eq(1, #w.view.tabs, "the tab opens")
    local lines = w.view.panels[tab]
    eq("#142 Refactor auth", texts(lines)[1])
    truthy(has_line(lines, "M src/a.lua"), vim.inspect(texts(lines)))
    eq(false, has_line(lines, "↻"), vim.inspect(texts(lines)))
    eq("src/a.lua", last_shown(w).file.path, "the first file opens")
    eq({ { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes)
  end)

  it("a merged PR reads no reviewed head and its byline says who merged it", function()
    local w = world()
    w.targets.answers.default = ok(pr_target(MERGED))
    local tab = open_pr(w)
    eq({}, w.reviewed.reads)
    eq("alice → main · ✓ checks · merged by bob · 1h ago", texts(w.view.panels[tab])[2])
  end)

  it("a review closed while its reviewed head is read draws nothing more and releases its pin once", function()
    local w = world()
    w.g.holding.reviewed = true
    local tab = open_pr(w)
    local draws = w.view.draws
    w.review:close(tab)
    w.g.release()
    eq(draws, w.view.draws)
    eq(0, #w.view.shown)
    eq({ need.pr(142) }, w.objects.unpins)
  end)

  it("a commit reads through need.oids of the commit and its parent and lists the commit's files", function()
    local w = world()
    w.targets.answers.default = ok({ kind = "commit", sha = C2, parent = C1, subject = "second", message = "second\n\nbody", author = "alice" })
    w.new():open({ kind = "commit", rev = { kind = "full", sha = C2 } })
    local tab = w.view.tabs[1]
    truthy(#w.objects.needs > 0, "objects were read")
    for _, n in ipairs(w.objects.needs) do
      eq(need.oids({ C2, C1 }).value, n)
    end
    eq({ { kind = "commit", sha = C2 } }, w.keys_asked)
    eq({}, w.objects.pins)
    truthy(has_line(w.view.panels[tab], "M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
    eq("commit " .. short(C2) .. " · alice", texts(w.view.panels[tab])[2])
    w.review:close(tab)
    eq({}, w.objects.unpins, "a commit holds no pin")
    eq({}, w.released)
  end)

  it("an open PR whose branch is checked out is reviewed in the user's files, with the divergence", function()
    local w = world()
    w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
    w.objects.counts[key(HEAD, LOCAL)] = 2
    w.objects.counts[key(LOCAL, HEAD)] = 1
    local tab = open_pr(w)
    local lines = texts(w.view.panels[tab])
    eq("alice → main · ✓ checks · checked out", lines[2])
    eq("⚠ local +2 / PR +1 (reviewing PR head)", lines[3])
    local s = last_shown(w)
    eq("worktree", s.file.kind)
    eq("/repo/src/a.lua", s.file.abs)
    eq(inline.render({ "one", "two", "three" }, { "one", "TWO", "three" }), s.file.render)
    eq(1, #vim.tbl_filter(function(a)
      return a.kind == "worktree"
    end, w.keys.attached), "the user's file attached as a working-tree buffer")
  end)
end)

-- dispatch -----------------------------------------------------------------------------------------------

describe("Review:dispatch", function()
  it("registers every Review action with the keys port, and a press dispatches it", function()
    local w = world()
    w.new()
    for _, id in ipairs({ "toggle_viewed", "open", "widen", "toggle_layout", "expand_diff", "next_file", "prev_file", "next_unviewed", "goto_worktree", "browse", "refresh", "close", "interdiff" }) do
      truthy(w.keys.handlers[id], id .. " has a handler")
    end
    eq(nil, w.keys.handlers.next_hunk)
    eq(nil, w.keys.handlers.submit)
    local tab = open_pr(w)
    w.keys.handlers.close(panel_ctx(tab))
    eq({ tab }, w.view.closed)
  end)

  it("<Space> stores the file viewed, records the reviewed head once, redraws and opens the next unviewed file", function()
    local w = world()
    local tab = open_pr(w)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(1, #w.store.saves)
    eq(BLOB_A, w.store.saves[1].viewed["src/a.lua"].value.blob)
    eq({ { pr = 142, head = HEAD, old = nil } }, w.reviewed.records)
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab])
    truthy(has_line(w.view.panels[tab], "✓ M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
    eq("src/b.lua", last_shown(w).file.path)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/b.lua"))
    eq(1, #w.reviewed.records, "the head is recorded once")
    eq("#142 · 2/3 · 0 drafts", w.view.labels[tab])
  end)

  it("<Space>: the first draw that counts the file viewed already has the panel cursor on the next unviewed file", function()
    local w = world()
    local tab = open_pr(w)
    local before = #w.view.log
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    local counted
    for i = before + 1, #w.view.log do
      local d = w.view.log[i]
      if not counted and d.what == "panel" and has_line(d.lines, "Files  1/3 viewed") then
        counted = d
      end
    end
    local drawn = assert(counted, "a draw counts the file viewed")
    local row = line_where(drawn.lines, function(a)
      return a.kind == "file" and a.path == "src/b.lua"
    end)
    eq(row, drawn.cursor, vim.inspect(texts(drawn.lines)))
  end)

  it("a file a later key opens wins over the next file an earlier <Space> opens once its save answers", function()
    local w = world()
    local tab = open_pr(w)
    w.g.holding.save = true
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua")) -- on to src/b.lua once saved
    w.review:dispatch(tab, "open", file_ctx(tab, "yarn.lock"))
    eq("yarn.lock", last_shown(w).file.path)
    local before = #w.view.log
    w.g.release()
    eq("yarn.lock", last_shown(w).file.path, "the later key's file stays shown")
    truthy(has_line(w.view.panels[tab], "Files  1/3 viewed"), vim.inspect(texts(w.view.panels[tab])))
    for i = before + 1, #w.view.log do
      eq(nil, w.view.log[i].cursor, "the panel cursor stays where the later key left it")
    end
  end)

  it("a key that opens a file without redrawing the panel leaves the panel cursor where the user put it", function()
    local w = world()
    local tab = open_pr(w)
    w.review:dispatch(tab, "next_file", { tab = tab, buf_kind = "object", line = 1 })
    eq("src/b.lua", last_shown(w).file.path)
    local before = #w.view.log
    w.review:reload_state(tab) -- a later redraw
    local redraws = vim.tbl_filter(function(d)
      return d.what == "panel"
    end, vim.list_slice(w.view.log, before + 1))
    truthy(#redraws > 0, "the reload redraws the panel")
    for _, d in ipairs(redraws) do
      eq(nil, d.cursor)
    end
  end)

  it("stops at a stale token: a tab closed while <Space> saves draws nothing after", function()
    local w = world()
    local tab = open_pr(w)
    local shown, draws = #w.view.shown, w.view.draws
    w.g.holding.save = true
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    w.review:close(tab)
    w.g.release()
    eq(draws, w.view.draws)
    eq(shown, #w.view.shown)
    eq({}, w.reviewed.records)
  end)

  it("t shows the same file side by side, attaching its base buffer, and t again goes back", function()
    local w = world()
    local tab = open_pr(w)
    local attached = #w.keys.attached
    w.review:dispatch(tab, "toggle_layout", { tab = tab, buf_kind = "object", line = 2 })
    local s = last_shown(w)
    eq("split", s.layout)
    eq("src/a.lua", s.file.path)
    eq(nil, s.line, "file_pane carries the cursor line")
    eq({ "object", "object" }, { w.keys.attached[attached + 1].kind, w.keys.attached[attached + 2].kind })
    w.review:dispatch(tab, "toggle_layout", { tab = tab, buf_kind = "object", line = 2 })
    eq("inline", last_shown(w).layout)
  end)

  it("AS-024: <CR> on the shown file's panel line walks its changes: the next one after the pane's line, wrapping to the first", function()
    local w = world()
    w.objects.files[MB]["src/a.lua"] = { "one", "two", "three", "four", "five" }
    w.objects.files[HEAD]["src/a.lua"] = { "one", "TWO", "three", "four", "FIVE" }
    local tab = open_pr(w)
    eq("src/a.lua", last_shown(w).file.path)
    eq({ 2, 5 }, last_shown(w).file.render.hunks)
    local walked = {}
    for _ = 1, 3 do
      w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
      eq("src/a.lua", last_shown(w).file.path)
      walked[#walked + 1] = last_shown(w).line
    end
    eq({ 2, 5, 2 }, walked, "each <CR> goes to the next change, the last wrapping to the first")

    -- a key pressed in the pane tells Review where its cursor is; t keeps that line
    w.review:dispatch(tab, "toggle_layout", { tab = tab, buf_kind = "object", line = 3 })
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq(5, last_shown(w).line, "the next change after the pane's line 3")

    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    eq("src/b.lua", last_shown(w).file.path)
    eq(nil, last_shown(w).line, "a file not yet shown opens as before")
  end)

  it("<CR> on a commit narrows to that commit's own diff, and <BS> widens back", function()
    local w = world()
    local tab = open_pr(w)
    local i = line_where(w.view.panels[tab], function(a)
      return a.kind == "toggle" and a.section == "commits"
    end)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = i, action = w.view.panels[tab][i].action })
    truthy(has_line(w.view.panels[tab], short(C2) .. " second"), "the commits expand")
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    truthy(vim.list_contains(w.objects.asked, "diff_files " .. key(C1, C2)), vim.inspect(w.objects.asked))
    truthy(has_line(w.view.panels[tab], "Narrowed to " .. short(C2) .. " second"), vim.inspect(texts(w.view.panels[tab])))
    truthy(not has_line(w.view.panels[tab], "src/b.lua"), "only the commit's files")
    eq(need.pr_oids(142, { C2, C1 }).value, w.objects.needs[#w.objects.needs])
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq(C2, last_shown(w).file.sha, "a narrowed review shows the file as the commit left it")
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "src/b.lua"), "the whole PR again")
    truthy(not has_line(w.view.panels[tab], "Narrowed"), "no narrowed line")
  end)

  it("gF opens the working tree's file at the line drift translates the cursor line to", function()
    local w = world()
    local tab = open_pr(w)
    -- the working tree has two lines more above line 2 than the PR head
    w.objects.diffs[key(HEAD, nil)] = {
      { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 2, old_lines = {}, new_lines = { "x", "y" } } } },
    }
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 2 })
    eq({ { abs = "/repo/src/a.lua", line = 4 } }, w.view.gotos)
  end)

  it("gF on a file the narrowed view leaves out opens nothing", function()
    local w = world()
    local tab = open_pr(w, { path = "src/b.lua", line = 1 })
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq("src/b.lua", last_shown(w).file.path, "the pane still shows the full view's file")
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 1 })
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "hunk", path = "src/b.lua", line = 1 } })
    eq({}, w.view.gotos)
    eq({}, w.notes)
  end)

  it("gF after narrowing translates the shown file's lines from the commit they were read at", function()
    local w = world()
    w.objects.files[HEAD]["src/a.lua"] = { "h0", "one", "TWO", "three" }
    local tab = open_pr(w)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq(HEAD, last_shown(w).file.sha, "the pane still shows the PR head's file")
    -- the working tree is the PR head: nothing changed from HEAD, `h0` added from C2
    w.objects.diffs[key(C2, nil)] = {
      { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "h0" } } } },
    }
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 3 })
    eq({ { abs = "/repo/src/a.lua", line = 3 } }, w.view.gotos)
  end)

  it("gF on a file the pane does not show reads it at the current view's head", function()
    local w = world()
    local tab = open_pr(w)
    w.objects.diffs[key(HEAD, nil)] = {
      { path = "src/b.lua", status = "M", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "b0" } } } },
    }
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "hunk", path = "src/b.lua", line = 2 } })
    truthy(vim.list_contains(w.objects.asked, ("show %s:src/b.lua"):format(HEAD)), vim.inspect(w.objects.asked))
    eq({ { abs = "/repo/src/b.lua", line = 3 } }, w.view.gotos)
  end)

  it("gF on a file the working tree deleted says so instead of opening it", function()
    local w = world()
    local tab = open_pr(w)
    w.objects.diffs[key(HEAD, nil)] = {
      { path = "src/a.lua", status = "D", binary = false, hunks = { { old_start = 1, old_count = 3, new_start = 0, new_count = 0, old_lines = { "one", "TWO", "three" }, new_lines = {} } } },
    }
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 2 })
    eq({}, w.view.gotos)
    eq(1, #w.notes)
  end)

  it("gx on the target line opens the PR, on a commit line the commit, in a file the blob at the line", function()
    local w = world()
    local tab = open_pr(w)
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "target" } })
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C1 } })
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "object", line = 2 })
    eq({
      "https://github.com/o/r/pull/142",
      "https://github.com/o/r/commit/" .. C1,
      "https://github.com/o/r/blob/" .. HEAD .. "/src/a.lua#L2",
    }, w.urls)
  end)

  it("AS-024: <CR> on the target's identity or byline line opens the target as gx does; elsewhere it opens no URL", function()
    local w = world()
    local tab = open_pr(w)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "target" } })
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 2, action = { kind = "target" } })
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 5, action = { kind = "description" } })
    eq({ "https://github.com/o/r/pull/142", "https://github.com/o/r/pull/142" }, w.urls)
  end)

  it("q closes the tab: keys detached, state closed, PR unpinned, its checkout released", function()
    local w = world()
    local tab = open_pr(w)
    local attached = {}
    for _, a in ipairs(w.keys.attached) do
      attached[a.bufnr] = true
    end
    w.review:dispatch(tab, "close", panel_ctx(tab))
    eq({ tab }, w.view.closed)
    eq({ need.pr(142) }, w.objects.unpins)
    eq({ 142 }, w.released)
    local detached = {}
    for _, d in ipairs(w.keys.detached) do
      eq(tab, d.tab)
      detached[d.bufnr] = true
    end
    eq(attached, detached)
    local refused
    w.states[1]:apply({}, function(r)
      refused = r
    end)
    eq(false, refused.ok, "the state is closed")
    w.review:close(tab)
    eq(1, #w.objects.unpins, "a second close does nothing")
  end)

  it("hands a thread or draft line to on_panel_item subscribers", function()
    local w = world()
    local items = {}
    w.new():on_open(function(h)
      h.on_panel_item(function(a)
        items[#items + 1] = a
      end)
    end)
    local tab = open_pr(w)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 9, action = { kind = "draft", id = "d1" } })
    eq({ { kind = "draft", id = "d1" } }, items)
  end)

  it("R refreshes the session, re-reads the PR and reloads the state; a PR merged since is rebuilt untracked", function()
    local w = world()
    local tab = open_pr(w)
    w.targets.answers[2] = ok(pr_target(MERGED))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq({ "manual" }, w.refreshes)
    eq({ kind = "pr", number = 142 }, w.targets.requests[2])
    eq(2, w.store.loads)
    eq("alice → main · ✓ checks · merged by bob · 1h ago", texts(w.view.panels[tab])[2])
    eq("merged_pr", w.review:handle(tab).target.kind)
    eq(2, #w.objects.pins)
    eq(1, #w.objects.unpins, "the tab keeps one pin")
    eq({ { 142, HEAD } }, w.reviewed.reads, "a merged PR reads no reviewed head")
    w.review:note_review_work(tab)
    eq({}, w.reviewed.records, "a merged PR records nothing")
  end)

  it("R on a PR closed since rebuilds it untracked: read-only byline, Comment only, nothing recorded", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }
    local tab = open_pr(w)
    truthy(has_line(w.view.panels[tab], "↻ 2 commits since your last look"), "the open PR is behind")
    w.targets.answers[2] = ok(pr_target(CLOSED))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq("alice → main · ✓ checks · closed without merging by carol · 2h ago", texts(w.view.panels[tab])[2])
    eq("closed_pr", w.review:handle(tab).target.kind)
    eq("closed_pr", w.review:target_kind(tab))
    eq({ "COMMENT" }, events_of(w.review:handle(tab).target))
    truthy(not has_line(w.view.panels[tab], "↻"), "a closed PR tracks no reviewed head")
    eq({ { 142, HEAD } }, w.reviewed.reads, "a closed PR reads no reviewed head")
    w.review:note_review_work(tab)
    eq({}, w.reviewed.records, "a closed PR records nothing")
    eq(1, #w.objects.unpins, "the tab keeps one pin")
  end)

  it("R on a merged PR reopened rebuilds it tracked: its reviewed head read, every event permitted, the panel's keys re-attached", function()
    local w = world()
    w.targets.answers.default = ok(pr_target(MERGED))
    w.targets.answers[2] = ok(pr_target(OPEN))
    local tab = open_pr(w)
    eq({}, w.reviewed.reads)
    eq({ "COMMENT" }, events_of(w.review:handle(tab).target))
    local panel_attaches = #attaches_of(w, w.view.panel_bufs[tab])
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq("alice → main · ✓ checks · snapshot", texts(w.view.panels[tab])[2])
    eq("open_pr", w.review:handle(tab).target.kind)
    eq("open_pr", w.review:target_kind(tab))
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, events_of(w.review:handle(tab).target))
    eq({ { 142, HEAD } }, w.reviewed.reads, "the reopened PR's reviewed head is read")
    truthy(has_line(w.view.panels[tab], "↻ 2 commits since your last look [i]"), vim.inspect(texts(w.view.panels[tab])))
    eq(panel_attaches + 1, #attaches_of(w, w.view.panel_bufs[tab]), "the panel's keys follow the open PR's kind (i, s)")
    w.review:note_review_work(tab)
    eq({ { pr = 142, head = HEAD, old = C1 } }, w.reviewed.records, "the reopened PR records its head")
  end)

  it("R on the same PR at the same head and state does not re-attach the panel", function()
    local w = world()
    local tab = open_pr(w)
    eq(1, #attaches_of(w, w.view.panel_bufs[tab]))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(1, #attaches_of(w, w.view.panel_bufs[tab]))
  end)

  it("R on a pushed head reads the reviewed head again and redraws the new files", function()
    local w = world()
    local tab = open_pr(w)
    local NEW = sha(0x77)
    w.objects.bases[key(BASE, NEW)] = MB
    w.objects.changes[key(MB, NEW)] = { { path = "src/c.lua", status = "A", blob = sha(0xc2) } }
    w.objects.files[NEW] = { ["src/c.lua"] = { "c" } }
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq({ { 142, HEAD }, { 142, NEW } }, w.reviewed.reads)
    truthy(has_line(w.view.panels[tab], "A src/c.lua"), vim.inspect(texts(w.view.panels[tab])))
    truthy(not has_line(w.view.panels[tab], "src/b.lua"), "the old head's files are gone")
  end)

  it("R on a pushed head keeps the panel it had until the new head's files are read", function()
    local w = world()
    local tab = open_pr(w)
    local NEW = sha(0x77)
    w.objects.bases[key(BASE, NEW)] = MB
    w.objects.changes[key(MB, NEW)] = { { path = "src/c.lua", status = "A", blob = sha(0xc2) } }
    w.objects.files[NEW] = { ["src/c.lua"] = { "c" } }
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
    w.g.holding.diff_files = true
    local before = #w.view.log
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    w.review:reload_state(tab) -- a document change before the rebuilt review's files are read
    eq(before, #w.view.log, "nothing drawn for the new head before its files are read")
    truthy(has_line(w.view.panels[tab], "src/b.lua"), "the old panel stays")
    w.g.release()
    local first = w.view.log[before + 1]
    eq("panel", first.what, "the pane already shows a file: the new panel waits for no file read")
    truthy(has_line(first.lines, "Files  0/1 viewed"), vim.inspect(texts(first.lines)))
    truthy(has_line(first.lines, "A src/c.lua"), vim.inspect(texts(first.lines)))
  end)

  it("R whose re-resolve fails keeps the tab and its pin and says why once", function()
    local w = world()
    local tab = open_pr(w)
    local before = texts(w.view.panels[tab])
    local failed = { kind = "fetch_failed", from = "github", op = "pr", detail = "HTTP 502" }
    w.targets.answers[2] = err(failed)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq({ kind = "pr", number = 142 }, w.targets.requests[2], "the PR was resolved again")
    eq(before, texts(w.view.panels[tab]), "the old panel is kept")
    eq({ { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes)
    eq({}, w.objects.unpins, "the tab's one pin is kept")
    truthy(w.review:handle(tab), "the review is still open")
    eq("open_pr", w.review:handle(tab).target.kind)
    eq(2, w.store.loads, "the state still reloads")
  end)

  it("R while rate limited queries nothing on GitHub and still reloads the state", function()
    local w = world()
    local tab = open_pr(w)
    w.refresh_answer = err({ kind = "rate_limited", reset_at = NOW + 60 })
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(1, #w.targets.requests)
    eq(2, w.store.loads)
    eq({}, w.notes, "the session shows its own failure")
  end)

  it("i shows only what changed since the last-reviewed head, from Interdiff", function()
    local w = world()
    local baseline = { reviewed = C1, commits = 1, rebased = false }
    w.reviewed.ref = { kind = "behind", baseline = baseline }
    w.interdiff_answer = ok({
      diffs = { { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "two" }, new_lines = { "TWO" } } } } },
      rebased = false,
    })
    local tab = open_pr(w)
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    eq({ { pr = 142, baseline = baseline, head = HEAD, paths = { "src/a.lua", "src/b.lua", "yarn.lock" } } }, w.interdiff_calls)
    local lines = w.view.panels[tab]
    truthy(has_line(lines, ("Interdiff  %s..%s"):format(short(C1), short(HEAD))), vim.inspect(texts(lines)))
    truthy(not has_line(lines, "src/b.lua"), "only the files that changed since")
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq({ "one", "two", "three" }, last_shown(w).file.base_lines, "the file at the reviewed head")
    eq(need.pr_oids(142, { C1 }).value, w.objects.needs[#w.objects.needs])
  end)

  it("i over a baseline that names no object id says so once, asks Interdiff nothing and keeps the files readable", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = "not-a-sha", commits = 1, rebased = false } }
    w.interdiff_answer = ok({ diffs = {}, rebased = false })
    local tab = open_pr(w)
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    eq({}, w.interdiff_calls)
    eq(1, #w.notes)
    eq(vim.log.levels.ERROR, w.notes[1].level)
    truthy(w.notes[1].msg:find("object_need", 1, true), w.notes[1].msg)
    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    eq("src/b.lua", last_shown(w).file.path)
    eq(need.pr(142), w.objects.needs[#w.objects.needs])
  end)

  it("a file the pane refuses to show is one local_failed message, and the tab stays", function()
    local w = world()
    w.view.refuse = "/repo/src/a.lua is not a readable file"
    local tab = open_pr(w)
    eq(1, #w.notes)
    truthy(w.notes[1].msg:find("is not a readable file", 1, true), w.notes[1].msg)
    eq({}, w.view.closed)
    truthy(w.review:handle(tab) ~= nil, "the review is still open")
  end)
end)

-- note_review_work, status, reload_state ------------------------------------------------------------------

describe("Review:note_review_work", function()
  it("records the loaded head the first time, and not again at that head", function()
    local w = world()
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    w.review:handle(tab).note_review_work()
    eq({ { pr = 142, head = HEAD, old = nil } }, w.reviewed.records)
  end)

  it("records nothing for a merged PR", function()
    local w = world()
    w.targets.answers.default = ok(pr_target(MERGED))
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq({}, w.reviewed.records)
  end)

  it("a lost reviewed-head CAS leaves the tab usable and records nothing again at that head", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }
    w.reviewed.record_answer = ok({ moved = false, now = C2 })
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq({ { pr = 142, head = HEAD, old = C1 } }, w.reviewed.records)
    w.review:note_review_work(tab)
    eq(1, #w.reviewed.records, "no second record against the stale old value")
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab], "later work still runs")
    eq({}, w.notes, "Reviewed passes its own failures to background; the tab says nothing")
  end)

  it("a failed reviewed-head record leaves the tab usable", function()
    local w = world()
    w.reviewed.record_answer = err({ kind = "local_failed", op = "update_ref", detail = "cannot lock ref" })
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq(1, #w.reviewed.records)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab])
    eq({}, w.notes)
  end)
end)

describe("Review:status and reload_state", function()
  it("status is the review summary, empty for a tab that reviews nothing", function()
    local w = world()
    local tab = open_pr(w)
    eq("#142 · 0/3 · 0 drafts", w.review:status(tab))
    eq("", w.review:status(tab + 1000))
  end)

  it("reload_state reloads the tab's document and redraws it", function()
    local w = world()
    local tab = open_pr(w)
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_viewed", viewed = { path = "src/a.lua", blob = BLOB_A } },
    }, { now = NOW, rev_ids = { "elsewhere" } })
    w.review:reload_state(tab)
    eq(2, w.store.loads)
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab])
  end)
end)

-- pick ----------------------------------------------------------------------------------------------------

describe("Review:pick", function()
  local function summary(n, opts)
    return vim.tbl_extend("force", {
      number = n,
      title = "PR " .. n,
      author = { kind = "user", login = "alice" },
      is_draft = false,
      head_ref = "topic-" .. n,
      head_oid = sha(0x200 + n),
      base_ref = "main",
      updated_at = NOW - n,
      review_requested = false,
      viewer_is_author = false,
      files = { { path = "src/a.lua", additions = 3, deletions = 1 } },
      files_truncated = false,
    }, opts or {})
  end

  it("lists the index's PRs, review requested first, under the hidden-PR header, and opens the one chosen", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = { summary(1), summary(2, { review_requested = true }) }, total_open = 30, shown = 2 }, at = NOW, tried_at = NOW }
    w.choose = 1
    w.new():pick()
    eq(1, #w.picks)
    eq({ header = "showing 2 of 30 open PRs" }, w.picks[1].opts)
    eq(2, w.picks[1].entries[1].pr.number)
    truthy(w.picks[1].entries[1].text:find("#2 PR 2", 1, true), w.picks[1].entries[1].text)
    eq({ kind = "pr", number = 2 }, w.targets.requests[1])
  end)

  it("from a stale index lists the PRs the stale index kept and opens the one chosen", function()
    local w = world()
    w.index = {
      kind = "stale",
      index = { prs = { summary(7), summary(8) }, total_open = 2, shown = 2 },
      at = NOW - 600,
      tried_at = NOW,
      error = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" },
    }
    w.choose = 2
    w.new():pick()
    eq(1, #w.picks)
    eq(
      { 7, 8 },
      vim.tbl_map(function(e)
        return e.pr.number
      end, w.picks[1].entries)
    )
    eq({ kind = "pr", number = 8 }, w.targets.requests[1])
    eq({}, w.notes)
  end)

  it("with a good index asks the Session for no refresh", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = { summary(1) }, total_open = 1, shown = 1 }, at = NOW, tried_at = NOW }
    w.new():pick()
    eq({ {}, 1 }, { w.refreshes, #w.picks })
  end)

  it("without a good index refreshes manually first, then lists the index that refresh read", function()
    for _, kind in ipairs({ "empty", "failing", "off" }) do
      local w = world()
      w.index = ({
        empty = { kind = "empty" },
        failing = { kind = "failing", tried_at = NOW, error = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" } },
        off = { kind = "off", reason = { kind = "gh_missing" } },
      })[kind]
      w.refresh_answer = ok({ kind = "fresh", index = { prs = { summary(4) }, total_open = 1, shown = 1 }, at = NOW, tried_at = NOW })
      w.new():pick()
      eq({ "manual" }, w.refreshes, kind)
      eq(1, #w.picks, kind)
      eq(4, w.picks[1].entries[1].pr.number, kind)
      eq({}, w.notes, kind)
    end
  end)

  it("when the refresh fails loudly opens no picker and adds nothing to the Session's line: never no open PRs", function()
    for _, e in ipairs({
      { kind = "fetch_failed", from = "github", op = "open_prs", detail = "HTTP 502: Bad Gateway" },
      { kind = "rate_limited", reset_at = NOW + 60 },
    }) do
      local w = world()
      w.index = { kind = "failing", tried_at = NOW, error = e }
      w.refresh_answer = err(e)
      w.new():pick()
      eq({ "manual" }, w.refreshes, e.kind)
      eq({ 0, {} }, { #w.picks, w.notes }, e.kind .. ": the Session shows a manual refresh's loud failure, at ERROR")
    end
  end)

  it("when the refresh fails quietly opens no picker and names why in one line, never no open PRs", function()
    local w = world()
    w.index = { kind = "off", reason = { kind = "gh_missing" } }
    w.refresh_answer = err({ kind = "gh_missing" })
    w.new():pick()
    eq(0, #w.picks)
    eq({ { msg = result.describe({ kind = "gh_missing" }), level = vim.log.levels.ERROR } }, w.notes)
  end)

  it("with no open PR opens no picker and says so in one line", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = {}, total_open = 0, shown = 0 }, at = NOW, tried_at = NOW }
    w.new():pick()
    eq(0, #w.picks)
    eq({ { msg = "lookout: no open PRs", level = vim.log.levels.INFO } }, w.notes)
  end)
end)

-- worktree --------------------------------------------------------------------------------------------------

describe("Review:worktree", function()
  it("creates the private checkout inside read_objects and reopens the review checked out · private", function()
    local w = world()
    local tab = open_pr(w)
    w.worktrees = { { dir = "/common/lookout/worktrees/r-142", head = HEAD } }
    w.review:worktree(tab)
    eq({ { pr = 142, head = HEAD } }, w.created)
    eq({ need.pr(142) }, w.objects.read_objects_needs)
    eq("alice → main · ✓ checks · checked out · private", texts(w.view.panels[tab])[2])
    local s = last_shown(w)
    eq("worktree", s.file.kind)
    eq("/common/lookout/worktrees/r-142/src/a.lua", s.file.abs)
    eq(1, #w.view.tabs, "the same tab")
  end)

  it("shows the private checkout's file before the panel names the private checkout", function()
    local w = world()
    local tab = open_pr(w)
    w.worktrees = { { dir = "/common/lookout/worktrees/r-142", head = HEAD } }
    local before = #w.view.log
    w.review:worktree(tab)
    local order = {}
    for i = before + 1, #w.view.log do
      local d = w.view.log[i]
      if d.what == "file" and d.file.kind == "worktree" then
        order[#order + 1] = "private file"
      elseif d.what == "panel" and texts(d.lines)[2] == "alice → main · ✓ checks · checked out · private" then
        order[#order + 1] = "private panel"
      end
    end
    eq("private file", order[1], vim.inspect(order))
    truthy(vim.list_contains(order, "private panel"), vim.inspect(order))
  end)

  it("a private checkout that cannot be created says so once and leaves the snapshot review", function()
    local w = world()
    local tab = open_pr(w)
    local e = { kind = "worktree_failed", detail = "disk full" }
    w.create_answer = err(e)
    w.review:worktree(tab)
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
    eq("alice → main · ✓ checks · snapshot", texts(w.view.panels[tab])[2])
  end)

  it("reopens only an open PR's review", function()
    local w = world()
    w.targets.answers.default = ok(pr_target(MERGED))
    local tab = open_pr(w)
    w.review:worktree(tab)
    eq({}, w.created)
    eq(1, #w.notes)
  end)
end)

-- buf_changed -------------------------------------------------------------------------------------------------

describe("Review:buf_changed", function()
  it("a branch review's edited file goes through BranchReview, its changes are applied and the pane redrawn", function()
    local w = branch_world()
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    local s = last_shown(w)
    eq("worktree", s.file.kind)
    eq("/repo/src/a.lua", s.file.abs)
    eq({ "one", "two", "three" }, s.file.base_lines)
    eq(inline.render({ "one", "two", "three" }, { "one", "TWO", "three" }), s.file.render)
    local note = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 3, last = 3 }, snapshot = { "three" }, body = "check" }
    w.branch_answer = ok({
      diff = { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 0, new_start = 2, new_count = 1, old_lines = {}, new_lines = { "new" } } } },
      changes = { { kind = "put_note", note = note } },
    })
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "new", "two", "three" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    eq(1, #w.branch_calls)
    eq("branch", w.branch_calls[1].target.kind)
    eq(1, #w.store.saves)
    eq("check", w.store.saves[1].notes.n1.value.body)
    eq(inline.render({ "one", "two", "three" }, { "one", "new", "two", "three" }), last_shown(w).file.render)
    truthy(has_line(w.view.panels[tab], "M src/a.lua  +1"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("a worktree file still shown after narrowing stays the editable file when edited, and the narrowed view keeps the commit's diff", function()
    local w = branch_world()
    w.objects.logs[MB .. ".." .. LOCAL] = w.objects.logs[MB .. ".." .. HEAD]
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    eq("worktree", last_shown(w).file.kind)
    local bufnr = worktree_buf(w)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    truthy(has_line(w.view.panels[tab], "Narrowed to " .. short(C2) .. " second"), vim.inspect(texts(w.view.panels[tab])))
    eq("worktree", last_shown(w).file.kind, "the pane still shows the working tree's file")
    w.branch_answer = ok({
      diff = { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 0, new_start = 2, new_count = 1, old_lines = {}, new_lines = { "new" } } } },
      changes = {},
    })
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "new", "two", "three" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    local s = last_shown(w)
    eq("worktree", s.file.kind, "an edited working-tree file is never redrawn as a read-only snapshot")
    eq("/repo/src/a.lua", s.file.abs)
    eq(inline.render({ "one", "two", "three" }, { "one", "new", "two", "three" }), s.file.render)
    truthy(has_line(w.view.panels[tab], "M src/a.lua  +1 −1"), "the narrowed view lists the commit's own counts: " .. vim.inspect(texts(w.view.panels[tab])))
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "M src/a.lua  +1"), vim.inspect(texts(w.view.panels[tab])))
    truthy(not has_line(w.view.panels[tab], "M src/a.lua  +1 −1"), "the whole branch carries the edit's counts: " .. vim.inspect(texts(w.view.panels[tab])))
  end)

  it("an edited file whose content cannot be hashed says so once and changes nothing: no stale blob is kept", function()
    local w = branch_world()
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    local shown, label = #w.view.shown, w.view.labels[tab]
    local panel_before = texts(w.view.panels[tab])
    local e = { kind = "local_failed", op = "git hash-object", detail = "disk full" }
    w.git.hash_object = function(_, cb)
      cb(err(e))
    end
    local note = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 3, last = 3 }, snapshot = { "three" }, body = "check" }
    w.branch_answer = ok({
      diff = { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 0, new_start = 2, new_count = 1, old_lines = {}, new_lines = { "new" } } } },
      changes = { { kind = "put_note", note = note } },
    })
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "new", "two", "three" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
    eq(0, #w.store.saves, "the relocations wait for an edit whose blob is known")
    eq(shown, #w.view.shown, "the pane is not redrawn")
    eq(label, w.view.labels[tab])
    eq(panel_before, texts(w.view.panels[tab]))
  end)

  it("ignores a buffer no branch review shows", function()
    local w = world()
    open_pr(w)
    w.review:buf_changed(9999)
    eq(0, #w.branch_calls)
  end)

  it("FR-064: a note BranchReview moves is listed moved (↷) at its new line, and one whose code the edit rewrote is outdated", function()
    local w = branch_world()
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    local moving = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 3, last = 3 }, snapshot = { "three" }, body = "moving" }
    local rewritten = { kind = "lines", id = "n2", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 1, last = 1 }, snapshot = { "one" }, body = "rewritten" }
    w.states[1]:apply({ { kind = "put_note", note = moving }, { kind = "put_note", note = rewritten } }, function() end)
    truthy(has_line(w.view.panels[tab], "src/a.lua:3  moving"), vim.inspect(texts(w.view.panels[tab])))
    w.branch_answer = ok({
      diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} },
      changes = { { kind = "put_note", note = vim.tbl_extend("force", moving, { range = { first = 4, last = 4 } }) } },
    })
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "new", "uno", "TWO", "three" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    local lines = w.view.panels[tab]
    truthy(has_line(lines, "src/a.lua:4 ↷  moving"), "moved, at its new line: " .. vim.inspect(texts(lines)))
    truthy(has_line(lines, "Outdated  1"), "the rewritten note is outdated: " .. vim.inspect(texts(lines)))
    truthy(has_line(lines, "src/a.lua:1  rewritten"), vim.inspect(texts(lines)))
  end)

  it("FR-064: an edit that moves no note still places the notes on the new content: a rewritten one goes outdated", function()
    local w = branch_world()
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    local n = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 3, last = 3 }, snapshot = { "three" }, body = "check" }
    w.states[1]:apply({ { kind = "put_note", note = n } }, function() end)
    truthy(has_line(w.view.panels[tab], "Outdated  0"), vim.inspect(texts(w.view.panels[tab])))
    w.branch_answer = ok({ diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} }, changes = {} })
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "TWO", "THREE" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    truthy(has_line(w.view.panels[tab], "Outdated  1"), vim.inspect(texts(w.view.panels[tab])))
    eq(1, #w.store.saves, "placing writes nothing: only the note's own put was saved")
  end)
end)

describe("Review:open of a branch review over the working tree as it is now", function()
  it("AS-069: a loaded buffer's unsaved edits count in the panel and show in the pane, and its blob is that content's", function()
    local w = branch_world()
    local bufnr = vim.api.nvim_create_buf(false, true)
    local edited = { "one", "TWO", "three", "four" }
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = edited, changedtick = 3 }
    w.new():open({ kind = "default" })
    vim.api.nvim_buf_delete(bufnr, { force = true })
    local tab = w.view.tabs[1]
    truthy(has_line(w.view.panels[tab], "M src/a.lua  +2 −1"), "counts the unsaved line: " .. vim.inspect(texts(w.view.panels[tab])))
    local s = last_shown(w)
    eq("worktree", s.file.kind)
    eq(inline.render({ "one", "two", "three" }, edited), s.file.render, "the pane diffs the buffer's lines")
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(vim.fn.sha256("one\nTWO\nthree\nfour\n"), w.store.saves[1].viewed["src/a.lua"].value.blob, "viewed at the content I have now")
  end)

  it("AS-069: a file changed only in a loaded buffer's unsaved edits is listed, counted from the merge base, with the generated-file rules applied", function()
    local w = branch_world()
    w.objects.files[MB]["src/c.lua"] = { "c1", "c2" }
    w.objects.files[MB]["src/gen.lua"] = { "g1" }
    w.objects.attrs["src/gen.lua"] = true
    local bufs = {}
    local function loaded(path, lines)
      local bufnr = vim.api.nvim_create_buf(false, true)
      bufs[#bufs + 1] = bufnr
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = path, lines = lines, changedtick = 3 }
    end
    loaded("src/c.lua", { "c1", "C2", "c3" })
    loaded("yarn.lock", { "v1", "v2" })
    loaded("src/gen.lua", { "G1" })
    w.new():open({ kind = "default" })
    for _, bufnr in ipairs(bufs) do
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
    local tab = w.view.tabs[1]
    local lines = w.view.panels[tab]
    truthy(has_line(lines, "M src/c.lua  +2 −1"), "the unsaved-only file and its counts: " .. vim.inspect(texts(lines)))
    truthy(has_line(lines, "▸ 2 generated (src/gen.lua …) collapsed"), "check-attr's and the lockfile's generated files collapsed: " .. vim.inspect(texts(lines)))
    truthy(has_line(lines, "Files  0/4 viewed"), "src/a.lua, src/c.lua, src/gen.lua, yarn.lock: " .. vim.inspect(texts(lines)))
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/c.lua"))
    eq(vim.fn.sha256("c1\nC2\nc3\n"), w.store.saves[1].viewed["src/c.lua"].value.blob, "viewed at the content I have now")
  end)

  it("AS-069: a loaded buffer whose lines are the merge base's, or of a file git does not track, lists nothing more", function()
    local w = branch_world()
    w.objects.files[MB]["src/c.lua"] = { "c1", "c2" }
    w.objects.files[MB]["src/empty.lua"] = {}
    local bufs = {}
    for path, lines in pairs({ ["src/c.lua"] = { "c1", "c2" }, ["src/empty.lua"] = { "" }, ["src/untracked.lua"] = { "u" } }) do
      local bufnr = vim.api.nvim_create_buf(false, true)
      bufs[#bufs + 1] = bufnr
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = path, lines = lines, changedtick = 3 }
    end
    w.new():open({ kind = "default" })
    for _, bufnr in ipairs(bufs) do
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
    local lines = w.view.panels[w.view.tabs[1]]
    for _, path in ipairs({ "src/c.lua", "src/empty.lua", "src/untracked.lua" }) do
      truthy(not has_line(lines, path), path .. " is not listed: " .. vim.inspect(texts(lines)))
    end
    eq({}, w.notes)
  end)

  it("AS-069: a loaded buffer of a file the merge base lacks and git does not report, or with the file's own lines, changes nothing", function()
    local w = branch_world()
    local same, other = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)
    w.view.snapshots[same] = { bufnr = same, path = "src/a.lua", lines = { "one", "TWO", "three" }, changedtick = 3 }
    w.view.snapshots[other] = { bufnr = other, path = "src/z.lua", lines = { "zzz" }, changedtick = 3 }
    w.new():open({ kind = "default" })
    vim.api.nvim_buf_delete(same, { force = true })
    vim.api.nvim_buf_delete(other, { force = true })
    local lines = w.view.panels[w.view.tabs[1]]
    truthy(has_line(lines, "M src/a.lua  +1 −1"), vim.inspect(texts(lines)))
    truthy(not has_line(lines, "src/z.lua"), "only the branch's files are listed: " .. vim.inspect(texts(lines)))
    eq(inline.render({ "one", "two", "three" }, { "one", "TWO", "three" }), last_shown(w).file.render)
  end)

  it("FR-107: a note whose code the branch moved since it was written is stored at its new line when the review opens, and listed moved (↷)", function()
    local w = branch_world()
    local n = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 2, last = 2 }, snapshot = { "three" }, body = "on three" }
    w.store.doc = review_doc.apply(review_doc.empty(repo.review_key(w.branch_target)), { { kind = "put_note", note = n } }, { now = 1, rev_ids = { "r1" } })
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    eq(1, #w.store.saves, "the move is stored, so y copies the note at its new line")
    eq({ first = 3, last = 3 }, w.store.saves[1].notes.n1.value.range)
    truthy(has_line(w.view.panels[tab], "src/a.lua:3 ↷  on three"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("FR-107: a note on its own code when the review opens is stored as it is and listed in place", function()
    local w = branch_world()
    local n = { kind = "lines", id = "n1", path = "src/a.lua", rev = { kind = "worktree" }, range = { first = 3, last = 3 }, snapshot = { "three" }, body = "on three" }
    w.store.doc = review_doc.apply(review_doc.empty(repo.review_key(w.branch_target)), { { kind = "put_note", note = n } }, { now = 1, rev_ids = { "r1" } })
    w.new():open({ kind = "default" })
    eq(0, #w.store.saves)
    truthy(has_line(w.view.panels[w.view.tabs[1]], "src/a.lua:3  on three"), vim.inspect(texts(w.view.panels[w.view.tabs[1]])))
  end)
end)
