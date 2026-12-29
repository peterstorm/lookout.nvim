-- The world review_spec, review_dispatch_spec, review_pick_spec and review_worktree_spec drive Review in
-- (round-2 review, s22 architecture-tech-lead-2: one 1900-line spec split by Review's entry points over
-- this one shared world): Review.new over in-memory collaborators, a fake ObjectStore whose reads answer
-- from tables (every need recorded; orchestrator.support.object_store), fake Targets, Reviewed, Checkouts,
-- Session, BranchReview and Interdiff, a recording view and key port, the real Placements, and the real
-- ReviewState over an in-memory StorePort. Every fake answers synchronously unless a test holds it, so each call has finished
-- by the time it returns. A spec takes the names it uses from
-- `local W = require("orchestrator.support.review_world")`.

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

local objects_support = require("orchestrator.support.object_store")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local MB, BASE, HEAD, LOCAL = sha(0xa), sha(0xb), sha(0xd), sha(0xf)
local C1, C2 = sha(0xe1), sha(0xe2)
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

---A fake ObjectStore (orchestrator.support.object_store) answering from in-memory tables; every read
---answers through the gate `g`, which holds it while `g.holding[<read>]` is set.
local function fake_objects(g)
  local o = objects_support.new({
    defer = function(name, deliver)
      g.run(name, deliver)
    end,
  })
  o.files = {} -- sha -> path -> lines
  o.changes = {} -- "base..head" -> FileChange[]
  o.diffs = {} -- "base..head" -> FileDiff[]
  o.logs = {} -- range -> LogCommit[]
  o.bases = {} -- "a..b" -> sha
  o.counts = {} -- "a..b" -> integer
  o.attrs = {} -- path -> boolean
  o.diff_files_error = nil -- an Error every diff_files answers, when set
  o.answers = {
    merge_base = function(a, b)
      return ok(o.bases[key(a, b)])
    end,
    diff_files = function(base, head)
      if o.diff_files_error then
        return err(o.diff_files_error)
      end
      return ok(o.changes[key(base, head)] or {})
    end,
    diff = function(base, head, paths)
      local all = o.diffs[key(base, head)] or {}
      if #paths == 0 then
        return ok(all)
      end
      return ok(vim.tbl_filter(function(d)
        return vim.list_contains(paths, d.path)
      end, all))
    end,
    log = function(range)
      return ok(o.logs[range] or {})
    end,
    show = function(rev, path)
      local lines = (o.files[rev] or {})[path]
      if lines then
        return ok(lines)
      end
      return err({ kind = "local_failed", op = "show", detail = ("%s has no %s"):format(rev, path) })
    end,
    check_attr = function(_, paths)
      local out = {}
      for _, p in ipairs(paths) do
        out[p] = o.attrs[p]
      end
      return ok(out)
    end,
    rev_list_count = function(a, b)
      return ok(o.counts[key(a, b)] or 0)
    end,
    is_ancestor = function()
      return ok(true)
    end,
  }
  return o
end

---The object reads `objects` recorded, one "<method> <args>" line each.
local function asked(objects)
  local formats = {
    merge_base = function(a, b)
      return "merge_base " .. key(a, b)
    end,
    diff_files = function(base, head)
      return "diff_files " .. key(base, head)
    end,
    diff = function(base, head, paths, context)
      return ("diff %s %s -U%d"):format(key(base, head), table.concat(paths, ","), context)
    end,
    log = function(range)
      return "log " .. range
    end,
    show = function(rev, path)
      return ("show %s:%s"):format(rev, path)
    end,
  }
  local out = {}
  for _, c in ipairs(objects.calls) do
    local format = formats[c.name]
    out[#out + 1] = format and format(unpack(c.args, 1, objects_support.ARITY[c.name])) or c.name
  end
  return out
end

---How many times src/a.lua was read at `rev` (a drift read of a draft or note written there).
local function show_reads(w, rev)
  return #vim.tbl_filter(function(c)
    return c.args[1] == rev and c.args[2] == "src/a.lua"
  end, w.objects.named("show"))
end

---A working-tree note "n1" on src/a.lua's line `line`, its snapshot { "three" }; `over` replaces fields.
local function worktree_note(line, body, over)
  return vim.tbl_extend("force", {
    kind = "lines",
    id = "n1",
    path = "src/a.lua",
    rev = { kind = "worktree" },
    range = { first = line, last = line },
    snapshot = { "three" },
    body = body,
  }, over or {})
end

local function fake_targets(objects)
  local t = { requests = {}, answers = {} }
  function t:resolve(request, cb)
    t.requests[#t.requests + 1] = request
    local a = t.answers[#t.requests] or t.answers.default
    if not a.ok then
      return cb(a)
    end
    local pr = a.value.pr
    cb(ok({ target = a.value, release = pr and objects:pin(need.pr(pr.number)) or function() end }))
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
    pane_line = 1, -- the pane's cursor line: a test moves it as the user would; showing a file does as the pane does
    gotos = {},
    absent = {}, -- abs -> true: the working tree has no such file
    cleared = {}, -- each tab whose pane was emptied, in order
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
    local was = v.shown[#v.shown]
    if line or not (was and was.tab == tab and was.file.path == file.path) then
      v.pane_line = line or 1
    end
    v.shown[#v.shown + 1] = { tab = tab, file = file, layout = layout, line = line }
    v.log[#v.log + 1] = { what = "file", tab = tab, file = file }
    local _, stops = inline.translate(file.render, file.lines, file.lines)
    return { head = buf(), base = layout == "split" and buf() or nil, line = v.pane_line, stops = stops }
  end
  function v.clear_pane(tab)
    v.cleared[#v.cleared + 1] = tab
  end
  function v.goto_worktree(abs, line)
    if v.absent[abs] then
      return false
    end
    v.gotos[#v.gotos + 1] = { abs = abs, line = line }
    return true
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
  local w = { g = g, notes = {}, logged = {}, urls = {}, picks = {}, keys_asked = {}, states = {}, refreshes = {}, disk = {} }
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
  function w.checkouts:kept()
    return {}
  end

  w.branch = {}
  function w.branch:on_change(t, edit, doc, cb)
    w.branch_calls[#w.branch_calls + 1] = { target = t, edit = edit, doc = doc }
    cb(w.branch_answer)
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
        log = function() end,
        now = function()
          return NOW
        end,
      }, token)
      w.states[#w.states + 1] = st
      return st
    end,
    checkouts = w.checkouts,
    placements = require("lookout.orchestrator.placements").new,
    branch = w.branch,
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
        if w.cancel then
          on_choice(nil) -- the user closed the picker without a choice
        elseif w.choose then
          on_choice(entries[w.choose])
        end
      end,
    },
    keys = w.keys,
    open_url = function(url)
      w.urls[#w.urls + 1] = url
      return nil, w.no_opener -- vim.ui.open's error, when a test says there is none
    end,
    read_file = function(abs, cb)
      local bytes = w.disk[abs]
      cb(bytes and ok(bytes) or err({ kind = "local_failed", op = "files.read", detail = abs .. ": ENOENT" }))
    end,
    notify = function(msg, level)
      w.notes[#w.notes + 1] = { msg = msg, level = level }
    end,
    log = function(line)
      w.logged[#w.logged + 1] = line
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

---The reads of what changed between the reviewed head C1 and HEAD, as asked: what `i` reads.
local function since_reads(w)
  return vim.tbl_filter(function(c)
    return c.args[1] == C1 and c.args[2] == HEAD
  end, w.objects.named("diff"))
end

---From now on the diff from C1 to HEAD fails with `e`; every other read answers as before.
local function fail_since(w, e)
  local diff = w.objects.answers.diff
  w.objects.answers.diff = function(base, head, paths)
    if base == C1 and head == HEAD then
      return err(e)
    end
    return diff(base, head, paths)
  end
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

return {
  MODULE = MODULE,
  config = config,
  inline = inline,
  need = need,
  repo = repo,
  result = result,
  review_doc = review_doc,
  review_state = review_state,
  submit = submit,
  target_core = target_core,
  objects_support = objects_support,
  results = results,
  ok = ok,
  err = err,
  sha = sha,
  MB = MB,
  BASE = BASE,
  HEAD = HEAD,
  LOCAL = LOCAL,
  C1 = C1,
  C2 = C2,
  BLOB_A = BLOB_A,
  BLOB_B = BLOB_B,
  BLOB_LOCK = BLOB_LOCK,
  NOW = NOW,
  REPO = REPO,
  core = core,
  OPEN = OPEN,
  MERGED = MERGED,
  CLOSED = CLOSED,
  events_of = events_of,
  pr_target = pr_target,
  key = key,
  short = short,
  gate = gate,
  fake_objects = fake_objects,
  asked = asked,
  show_reads = show_reads,
  worktree_note = worktree_note,
  fake_targets = fake_targets,
  fake_reviewed = fake_reviewed,
  fake_store = fake_store,
  fake_view = fake_view,
  fake_keys = fake_keys,
  world = world,
  since_reads = since_reads,
  fail_since = fail_since,
  texts = texts,
  has_line = has_line,
  line_where = line_where,
  open_pr = open_pr,
  last_shown = last_shown,
  branch_world = branch_world,
  worktree_buf = worktree_buf,
  attaches_of = attaches_of,
  file_ctx = file_ctx,
  panel_ctx = panel_ctx,
}
