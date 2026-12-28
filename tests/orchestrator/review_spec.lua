-- Review:open (AD-20, AD-24, AD-25; FR-030, FR-033, FR-035, FR-036, FR-037, FR-038, FR-039, FR-040, FR-010):
-- resolving, loading and showing a review tab, placing its drafts and notes through the tab's Placements
-- (FR-020, FR-023 to FR-026); and every flow of Review, closed at each of its awaits (FR-031).
-- Driven through the shared world in orchestrator.support.review_world, with the real Placements.

local W = require("orchestrator.support.review_world")
local inline, need, repo, result, review_doc, ok = W.inline, W.need, W.repo, W.result, W.review_doc, W.ok
local err, sha, MB, BASE, HEAD, LOCAL = W.err, W.sha, W.MB, W.BASE, W.HEAD, W.LOCAL
local C1, C2, NOW, OPEN, MERGED, pr_target = W.C1, W.C2, W.NOW, W.OPEN, W.MERGED, W.pr_target
local key, short, asked, show_reads, texts = W.key, W.short, W.asked, W.show_reads, W.texts
local has_line, open_pr, last_shown, file_ctx, panel_ctx = W.has_line, W.open_pr, W.last_shown, W.file_ctx, W.panel_ctx
local worktree_note, worktree_buf = W.worktree_note, W.worktree_buf
local placements = require("lookout.orchestrator.placements")

---`w` whose Review builds real Placements, each one kept in `w.built`.
local function with_placements(w)
  w.built = {}
  w.deps.placements = function(deps)
    local p = placements.new(deps)
    w.built[#w.built + 1] = p
    return p
  end
  return w
end

local function world()
  return with_placements(W.world())
end

local function branch_world()
  return with_placements(W.branch_world())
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
    held(ok({ target = pr_target(), release = w.objects:pin(need.pr(142)) }))
    eq(1, #w.view.tabs)
  end)

  it("reads every object of a PR through objects:reads(need.pr(n))", function()
    local w = world()
    open_pr(w)
    truthy(#w.objects.needs > 0, "objects were read")
    for _, n in ipairs(w.objects.needs) do
      eq(need.pr(142), n)
    end
    truthy(vim.list_contains(asked(w.objects), "merge_base " .. key(BASE, HEAD)), "the merge base of base and head")
    truthy(vim.list_contains(asked(w.objects), "diff_files " .. key(MB, HEAD)), "the files from the merge base")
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
      deleted = false,
      base = MB,
      base_path = "src/a.lua",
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
    eq({ need.pr(142) }, w.objects.released)
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
  end)

  it("a tab Neovim refuses to open releases the pin and says why once", function()
    local w = world()
    w.view.open_tab = function()
      error("E36: Not enough room", 0)
    end
    open_pr(w)
    eq({ need.pr(142) }, w.objects.released)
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
    truthy(vim.list_contains(asked(w.objects), ("show %s:src/a.lua"):format(C1)), "the draft's file at its commit")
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
    w.g.holding.show = true
    local tab = open_pr(w)
    eq(1, show_reads(w, C1), "the open's placement started the read")
    w.review:reload_state(tab) -- a document change while the read is out places again
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(1, show_reads(w, C1), "the later placements joined it")
    w.g.release()
    await(function()
      return w.view.panels[tab] ~= nil and has_line(w.view.panels[tab], "src/a.lua:3  kept body")
    end, nil, "placed through the one read")
    eq(1, show_reads(w, C1))
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(1, show_reads(w, C1), "a read drift is kept for the span's life")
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
    eq(1, #w.notes, vim.inspect(w.notes))
    truthy(w.notes[1].msg:find("a LEFT-side line at " .. C1 .. " has no PR base", 1, true), "says why: " .. w.notes[1].msg)
  end)

  it("a draft and two notes whose drift cannot be read are placed outdated and said in one line at WARN, naming their path, commit and why; R reads it again", function()
    local w = world()
    local C9 = sha(0xe9)
    w.targets.answers.default = ok({ kind = "commit", sha = C2, parent = C1, subject = "second", message = "second", author = "alice" })
    local function note(id, path)
      return { kind = "lines", id = id, path = path, rev = { kind = "commit", sha = C9 }, range = { first = 1, last = 1 }, snapshot = { "one" }, body = id .. " body" }
    end
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "commit", sha = C2 }), {
      { kind = "put_note", note = note("n1", "src/a.lua") },
      { kind = "put_note", note = note("n2", "src/a.lua") },
      { kind = "put_draft", draft = { kind = "line", id = "d1", path = "src/a.lua", side = "RIGHT", commit = C9, line = 1, snapshot = { "one" }, body = "d1 body" } },
    }, { now = NOW, rev_ids = { "r1", "r2", "r3" } })
    w.new():open({ kind = "commit", rev = { kind = "full", sha = C2 } })
    local tab = w.view.tabs[1]
    eq(1, #w.notes, "one path and commit, one line: " .. vim.inspect(w.notes))
    eq(vim.log.levels.WARN, w.notes[1].level)
    local msg = w.notes[1].msg
    truthy(msg:find("1 draft and 2 notes on src/a.lua written at " .. short(C9) .. " are outdated", 1, true), msg)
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
    local tab = open_pr(w)
    eq(1, show_reads(w, C9))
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
    eq(2, show_reads(w, C9), "one read for the R")
    eq({ w.notes[1].msg, w.notes[1].msg }, vim.tbl_map(function(n)
      return n.msg
    end, w.notes), "said once for the R")
    w.review:reload_state(tab) -- FocusGained
    await(function()
      return #w.notes == 3
    end, nil, "a FocusGained reload reads it again")
    eq(3, show_reads(w, C9), "one read for the FocusGained reload")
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
    eq({ need.pr(142) }, w.objects.released)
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
    eq({}, w.objects.released, "a commit holds no pin")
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

-- Placements (AD-1; FR-020, FR-023 to FR-026) ---------------------------------------------------------------

describe("Review's placements", function()
  local GONE, NEW = sha(0xe9), sha(0x77) -- a commit no read answers at; a pushed head
  local WARN = vim.log.levels.WARN

  local function draft(id, side, commit, line, code)
    return { kind = "line", id = id, path = "src/a.lua", side = side, commit = commit, line = line, snapshot = { code }, body = id }
  end

  local function note(id, commit, line, code)
    return worktree_note(line, id, { id = id, rev = { kind = "commit", sha = commit }, snapshot = { code } })
  end

  ---Stores `drafts` and `notes` in the review file of `review_key` (default: PR #142's).
  local function store(w, drafts, notes, review_key)
    local changes, revs = {}, {}
    for _, d in ipairs(drafts) do
      changes[#changes + 1] = { kind = "put_draft", draft = d }
    end
    for _, n in ipairs(notes) do
      changes[#changes + 1] = { kind = "put_note", note = n }
    end
    for i = 1, #changes do
      revs[i] = "seed" .. i
    end
    w.store.doc = review_doc.apply(review_doc.empty(review_key or { kind = "pr", n = 142 }), changes, { now = NOW, rev_ids = revs })
  end

  ---The next R finds the PR at NEW, whose src/a.lua is the head's under two more lines.
  local function push(w)
    w.objects.bases[key(BASE, NEW)] = MB
    w.objects.changes[key(MB, NEW)] = { { path = "src/a.lua", status = "M", blob = sha(0xa2) } }
    w.objects.files[NEW] = { ["src/a.lua"] = { "new 1", "new 2", "one", "TWO", "three" } }
    w.targets.answers[#w.targets.requests + 1] = ok(pr_target(OPEN, { head_oid = NEW }))
  end

  local function lists(w, tab, line)
    truthy(has_line(w.view.panels[tab], line), ("no %q in %s"):format(line, vim.inspect(texts(w.view.panels[tab]))))
  end

  local function messages(w)
    return vim.tbl_map(function(n)
      return n.msg
    end, w.notes)
  end

  ---What `p` answers a call, nil while it waits: each item's first line, or its cause when outdated.
  local function ask(p)
    local got = {}
    p:placed(function(placed)
      got.at = {}
      for _, list in ipairs({ placed.drafts, placed.notes }) do
        for _, item in ipairs(list) do
          local r = item.relocation
          got.at[(item.draft or item.note).id] = r.range and r.range.first or r.cause
        end
      end
    end)
    return got
  end

  it("FR-020: each tab has one Placements, made as it opens; its handle offers `placed` alone, the same through R and a narrowed view", function()
    local w = world()
    local seen
    w.new():on_open(function(h)
      seen = seen or h.placements
    end)
    local tab = open_pr(w)
    eq({ "placed" }, vim.tbl_keys(seen), "a handle's consumer cannot load a span nor forget a read")
    push(w)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq(1, #w.built)
    truthy(w.review:handle(tab).placements == seen, "the same one")
    local other = open_pr(w)
    eq(2, #w.built)
    truthy(w.review:handle(other).placements ~= seen, "another tab has its own")
  end)

  it("FR-020: the panel and a call made as the tab opens are placed from the same reads", function()
    local w = world()
    w.objects.files[C1] = { ["src/a.lua"] = { "three" } }
    store(w, { draft("d", "RIGHT", C1, 1, "three") }, { note("n", C1, 1, "three") })
    local early
    w.new():on_open(function(h)
      early = ask(h.placements)
      eq(nil, early.at, "no span is loaded yet")
    end)
    local tab = open_pr(w)
    eq({ d = 3, n = 3 }, early.at)
    lists(w, tab, "src/a.lua:3 ↷  d")
    lists(w, tab, "src/a.lua:3 ↷  n")
    eq(1, show_reads(w, C1))
  end)

  for _, by in ipairs({ "R", "FocusGained" }) do
    it(("AS-019: %s reads an unreadable item drift again: failing, the one line is said again; read, the items are placed by it"):format(by), function()
      local w = world()
      store(w, { draft("d", "RIGHT", GONE, 1, "three") }, { note("n", GONE, 1, "three") })
      local tab = open_pr(w)
      local function again()
        if by == "R" then
          w.review:dispatch(tab, "refresh", panel_ctx(tab))
        else
          w.review:reload_state(tab)
        end
      end
      lists(w, tab, "Outdated  2")
      eq({ 1, WARN }, { #w.notes, w.notes[1].level })
      local line = w.notes[1].msg
      truthy(line:find("1 draft and 1 note on src/a.lua written at " .. short(GONE), 1, true), line)
      again()
      eq({ line, line }, messages(w))
      eq(2, show_reads(w, GONE))

      w.objects.files[GONE] = { ["src/a.lua"] = { "three" } }
      again()
      lists(w, tab, "src/a.lua:3 ↷  d")
      lists(w, tab, "src/a.lua:3 ↷  n")
      eq({ line, line }, messages(w))
      eq(3, show_reads(w, GONE))
    end)
  end

  it("FR-023: an unreadable item drift stays unreadable through document changes, though it could be read by then", function()
    local w = world()
    store(w, { draft("d", "RIGHT", GONE, 1, "three") }, { note("n", GONE, 1, "three") })
    local tab = open_pr(w)
    w.objects.files[GONE] = { ["src/a.lua"] = { "three" } }
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    lists(w, tab, "Outdated  2")
    eq({ 1, 1 }, { show_reads(w, GONE), #w.notes })
  end)

  it("AS-020: R on a pushed head reads every item drift afresh; narrowing and widening read none and move nothing", function()
    local w = world()
    store(w, { draft("d", "RIGHT", C1, 3, "three") }, {})
    local tab = open_pr(w)
    lists(w, tab, "src/a.lua:3  d")
    push(w)
    w.objects.logs[MB .. ".." .. NEW] = w.objects.logs[MB .. ".." .. HEAD]
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    lists(w, tab, "src/a.lua:5 ↷  d")
    eq(2, show_reads(w, C1))

    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq(3, show_reads(w, C1), "C2's parent is C1: the pane's file is read there once, as the base")
    lists(w, tab, "Narrowed")
    lists(w, tab, "src/a.lua:5 ↷  d")
    local handle = w.review:handle(tab)
    local reads = #w.objects.calls
    eq({ d = 5 }, ask(handle.placements).at)
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    lists(w, tab, "src/a.lua:5 ↷  d")
    eq({ d = 5 }, ask(handle.placements).at)
    eq({}, vim.tbl_filter(function(c)
      return c.name == "merge_base" or c.name == "show" and c.args[1] == C1
    end, vim.list_slice(w.objects.calls, reads + 1)))
  end)

  it("AS-021: an item drift read that fails after its tab closed draws nothing and says nothing", function()
    for _, closes in ipairs({ false, true }) do
      local w = world()
      store(w, { draft("d", "RIGHT", GONE, 1, "one") }, {})
      w.g.holding.show = true
      local tab = open_pr(w)
      eq(1, show_reads(w, GONE), "the read is out")
      if closes then
        w.review:close(tab)
      end
      w.g.release()
      eq(closes and { 0, 0 } or { 1, 2 }, { #w.notes, #w.view.log }, closes and "closed" or "control: still open")
    end
  end)

  it("FR-026: a read of the earlier span failing after R loaded another neither warns nor touches the new placements", function()
    local w = world()
    store(w, { draft("d", "RIGHT", GONE, 1, "three") }, {})
    local tab = open_pr(w)
    eq(1, #w.notes)
    w.g.holding.show = true
    w.review:reload_state(tab) -- reads it again: a failure, held
    eq(2, show_reads(w, GONE))
    w.objects.files[GONE] = { ["src/a.lua"] = { "three" } }
    push(w)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(3, show_reads(w, GONE), "the new span reads it for itself")
    w.g.release()
    lists(w, tab, "src/a.lua:5 ↷  d")
    eq(1, #w.notes, vim.inspect(w.notes))
  end)

  it("FR-024: a LEFT draft stands on the base of the span the tab loaded, in a narrowed view too", function()
    local w = world()
    local fork = sha(0x5)
    w.objects.bases[key(BASE, C1)] = fork
    w.objects.files[fork] = { ["src/a.lua"] = { "two", "three" } } -- the loaded base has "one" above them
    store(w, { draft("left", "LEFT", C1, 1, "two") }, {})
    local tab = open_pr(w)
    lists(w, tab, "src/a.lua:2 ↷  left")
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    lists(w, tab, "Narrowed")
    lists(w, tab, "src/a.lua:2 ↷  left")
    eq({ left = 2 }, ask(w.review:handle(tab).placements).at)
    eq({}, w.notes)
  end)

  it("FR-025: a working-tree note stands on the content the tab has: moved once a relocation moved it, outdated once its code is gone", function()
    local w = branch_world()
    store(w, {}, { worktree_note(3, "on three") }, repo.review_key(w.branch_target))
    w.view.snapshots = {}
    w.objects.files[MB]["src/a.lua"] = { "one", "two", "three" }
    local bufnr = vim.api.nvim_get_current_buf()
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "TWO", "three" }, changedtick = 1 }
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    lists(w, tab, "src/a.lua:3  on three")
    local function edit(lines, changes)
      local shown = worktree_buf(w)
      w.branch_answer = ok({ diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} }, changes = changes })
      w.view.snapshots[shown] = { bufnr = shown, path = "src/a.lua", lines = lines, changedtick = 2 }
      w.review:buf_changed(shown)
    end
    edit({ "zero", "one", "TWO", "three" }, { { kind = "put_note", note = worktree_note(4, "on three") } })
    lists(w, tab, "src/a.lua:4 ↷  on three")
    eq({ n1 = 4 }, ask(w.review:handle(tab).placements).at)
    edit({ "zero", "one", "TWO", "other" }, {})
    lists(w, tab, "Outdated  1")
    eq({}, w.notes)
  end)

  -- A failed load (AD-1): Placements is not stepped -----------------------------------------------------------

  local FAILED = { kind = "local_failed", op = "merge_base", detail = "bad object" }
  local HEADER = { "#142 Refactor auth", "alice → main · ✓ checks · snapshot" }

  it("a span that cannot be read leaves the header alone and its callers waiting, answered once an R loads one", function()
    local w = world()
    store(w, { draft("d", "RIGHT", C1, 3, "three") }, {})
    local merge_base = w.objects.answers.merge_base
    w.objects.answers.merge_base = err(FAILED)
    local tab = open_pr(w)
    local waiting = ask(w.review:handle(tab).placements)
    eq(HEADER, texts(w.view.panels[tab]))
    eq({ { msg = result.describe(FAILED), level = vim.log.levels.ERROR } }, w.notes)
    local draws = w.view.draws
    w.review:reload_state(tab)
    eq({ draws + 1, HEADER }, { w.view.draws, texts(w.view.panels[tab]) }, "a document change redraws the header alone")
    eq({ nil, 0 }, { waiting.at, show_reads(w, C1) })
    w.objects.answers.merge_base = merge_base
    push(w)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq({ d = 5 }, waiting.at)
    lists(w, tab, "src/a.lua:5 ↷  d")
  end)

  it("an R whose span cannot be read leaves placements on the span before it", function()
    local w = world()
    store(w, { draft("d", "RIGHT", C1, 3, "three") }, {})
    local tab = open_pr(w)
    push(w)
    w.objects.answers.merge_base = err(FAILED)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(HEADER, texts(w.view.panels[tab]))
    eq({ d = 3 }, ask(w.review:handle(tab).placements).at)
    eq({ 1, 1 }, { show_reads(w, C1), #w.notes })
  end)

  it("a span whose files cannot be read is placed on, its panel the header alone", function()
    local w = world()
    store(w, { draft("d", "RIGHT", C1, 3, "three") }, {})
    w.objects.diff_files_error = FAILED
    local tab = open_pr(w)
    eq({ d = 3 }, ask(w.review:handle(tab).placements).at)
    eq(HEADER, texts(w.view.panels[tab]))
    eq(1, #w.notes)
  end)

  it("a span with neither a head nor a working tree is refused, said once, and leaves the header alone", function()
    local w = branch_world()
    w.branch_target.root = nil
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    eq(nil, ask(w.review:handle(tab).placements).at)
    eq(1, #w.notes, vim.inspect(w.notes))
    truthy(w.notes[1].msg:find("placements.span", 1, true), w.notes[1].msg)
    eq(false, has_line(w.view.panels[tab], "Files"))
  end)
end)

-- View flows (FR-031) -----------------------------------------------------------------------------------------

describe("Review's view flows", function()
  ---From now on every port of `w` answers only through the function this returns: it delivers the oldest
  ---answer out, false when none is. `w.asked` lists the ports asked since, `w.stale()` ends the generation of
  ---the review opened last, which nothing outside Review can do before its tab exists.
  local function hold(w)
    local out = {}
    w.asked = {}
    local function later(name, deliver)
      w.asked[#w.asked + 1] = name
      out[#out + 1] = deliver
    end
    w.g.run = later -- the object reads, reviewed:read and the store's save
    for name, port in pairs({
      resolve = w.targets,
      facts = w.git,
      worktree_list = w.git,
      hash_object = w.git,
      load = w.store,
      refresh = w.session,
      create = w.checkouts,
      record = w.reviewed,
      compute = w.interdiff,
      on_change = w.branch,
    }) do
      local real = port[name]
      port[name] = function(...)
        local n = select("#", ...)
        local args = { ... }
        local cb = args[n]
        args[n] = function(r)
          later(name, function()
            cb(r)
          end)
        end
        real(unpack(args, 1, n))
      end
    end
    return function()
      local deliver = table.remove(out, 1)
      if deliver then
        deliver()
      end
      return deliver ~= nil
    end
  end

  ---Builds `w`'s Review over Generations whose last key `w.stale()` drops. Review is loaded afresh, over the
  ---async module changed here: another spec may have loaded either again since.
  local function build(w)
    local async, loaded = require("lookout.async"), package.loaded[W.MODULE]
    local real = async.Generations.new
    package.loaded[W.MODULE] = nil
    async.Generations.new = function()
      local gens = real()
      local bump = gens.bump
      function gens:bump(key)
        w.stale = function()
          gens:drop(key)
        end
        return bump(self, key)
      end
      return gens
    end
    local built, why = pcall(w.new)
    async.Generations.new = real
    package.loaded[W.MODULE] = loaded
    truthy(built, why)
    return w
  end

  ---PR #142 checked out by the user at another commit than its head: opening it counts the divergence.
  local function checked_out()
    local w = world()
    w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
    return build(w)
  end

  ---What a user of `w` sees, or is told, so far.
  local function seen(w)
    return vim.deepcopy({ log = w.view.log, labels = w.view.labels, gotos = w.view.gotos, notes = w.notes })
  end

  ---Every flow a tab starts: the world it needs, what starts it, and what it still asks once its tab closed while
  ---an ask was out (`owes`: ask -> next ask), because the user's work was stored.
  local FLOWS = {
    { name = "R on the same head", start = function(w, tab)
      w.review:dispatch(tab, "refresh", panel_ctx(tab))
    end },
    { name = "R on a pushed head", start = function(w, tab)
      local NEW = sha(0x77)
      w.objects.bases[key(BASE, NEW)] = MB
      w.objects.changes[key(MB, NEW)] = { { path = "src/a.lua", status = "M", blob = sha(0xa2) } }
      w.objects.files[NEW] = { ["src/a.lua"] = { "one", "TWO" } }
      w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
      w.review:dispatch(tab, "refresh", panel_ctx(tab))
    end },
    { name = ":Review worktree", start = function(w, tab)
      w.worktrees = { { dir = "/common/lookout/worktrees/r-142", head = LOCAL } }
      w.review:worktree(tab)
    end },
    { name = "<Space>", owes = { save = "record" }, start = function(w, tab)
      w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    end },
    { name = "<CR> on a commit", start = function(w, tab)
      w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    end },
    { name = "gF on a file the pane does not show", start = function(w, tab)
      w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "hunk", path = "src/b.lua", line = 2 } })
    end },
    { name = "i", start = function(w, tab)
      w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    end },
    { name = "note_review_work", start = function(w, tab)
      w.review:note_review_work(tab)
    end },
    { name = "a FocusGained reload", start = function(w, tab)
      w.review:reload_state(tab)
    end },
    { name = "an edit of a branch review's file", branch = true, start = function(w)
      local bufnr = worktree_buf(w)
      w.branch_answer = ok({
        diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} },
        changes = { { kind = "put_note", note = worktree_note(3, "moved") } },
      })
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "new", "three" }, changedtick = 7 }
      w.review:buf_changed(bufnr)
    end },
  }

  ---`flow`'s world with its tab open, every port still answering at once.
  local function opened(flow)
    local w = build(flow.branch and branch_world() or world())
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
    w.interdiff_answer = ok({ diffs = { { path = "src/a.lua", status = "M", binary = false, hunks = {} } }, rebased = false })
    w.review:open(flow.branch and { kind = "default" } or { kind = "pr", number = 142 })
    return w, w.view.tabs[1]
  end

  for _, flow in ipairs(FLOWS) do
    it(("AS-023: %s ends without a word at whichever await its tab closes, and holds no pin"):format(flow.name), function()
      local answered = 0
      while true do
        local w, tab = opened(flow)
        local answer = hold(w)
        flow.start(w, tab)
        truthy(#w.asked > 0, "the flow awaits")
        for _ = 1, answered do
          answer()
        end
        w.review:close(tab)
        local before, asked = seen(w), vim.list_slice(w.asked)
        asked[#asked + 1] = (flow.owes or {})[asked[#asked]]
        local out = 0
        while answer() do
          out = out + 1
        end
        local at = ("closed after %d answers, of %s"):format(answered, table.concat(w.asked, " "))
        eq(before, seen(w), at)
        eq(asked, w.asked, at .. ": it asks nothing more, but for what the stored work owes")
        eq(#w.objects.pins, #w.objects.released, at)
        if out == 0 then
          break
        end
        answered = answered + 1
      end
      truthy(answered > 0, "closed at one await at least")
    end)

    it(("AS-024: %s, its tab open, draws what it draws when every port answers at once"):format(flow.name), function()
      local w, tab = opened(flow)
      flow.start(w, tab)
      local held, held_tab = opened(flow)
      local answer = hold(held)
      flow.start(held, held_tab)
      while answer() do
      end
      eq(seen(w), seen(held))
      eq(#w.objects.released, #held.objects.released)
    end)
  end

  it("AS-023: an open that goes stale at any await releases its pin once and closes its state, saying nothing; the tab owns both once it exists", function()
    local answered, before_tab = 0, 0
    while true do
      local w = checked_out()
      local answer = hold(w)
      w.review:open({ kind = "pr", number = 142 })
      for _ = 1, answered do
        answer()
      end
      local tab = w.view.tabs[1]
      if tab then
        eq({}, w.objects.released, "the tab holds the pin")
        w.review:close(tab)
        eq(1, #w.objects.released)
      else
        before_tab = before_tab + 1
        w.stale()
      end
      local before = seen(w)
      local out = 0
      while answer() do
        out = out + 1
      end
      local at = ("stale after %d answers, of %s"):format(answered, table.concat(w.asked, " "))
      eq(before, seen(w), at)
      eq({ need.pr(142) }, w.objects.released, at)
      eq(tab and 1 or 0, #w.view.tabs, at)
      if w.states[1] then
        local refused
        w.states[1]:apply({}, function(r)
          refused = r
        end)
        eq(false, refused.ok, at .. ": the state is closed")
      end
      if out == 0 then
        break
      end
      answered = answered + 1
    end
    eq(5, before_tab, "resolve, facts, two counts and the state's load")
    truthy(answered > before_tab, "and every await after the tab opened")
  end)

  it("AS-023: an open whose target or state cannot be read says nothing once it is stale; current, it says why once", function()
    local failed = { kind = "local_failed", op = "store.load", detail = "the lock is held" }
    for _, case in ipairs({
      { name = "resolve", pins = 0, break_it = function(w)
        w.targets.answers.default = err(failed)
      end },
      { name = "load", pins = 1, break_it = function(w)
        w.store.fail_load = failed
      end },
    }) do
      for _, stale in ipairs({ true, false }) do
        local w = checked_out()
        case.break_it(w)
        local answer = hold(w)
        w.review:open({ kind = "pr", number = 142 })
        while w.asked[#w.asked] ~= case.name do
          answer()
        end
        if stale then
          w.stale()
        end
        while answer() do
        end
        eq(stale and {} or { { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes, case.name)
        eq({ case.pins, 0 }, { #w.objects.released, #w.view.tabs }, case.name)
      end
    end
  end)

  it("an open whose divergence from the checkout cannot be counted releases its pin once and says why", function()
    local w = checked_out()
    local failed = { kind = "local_failed", op = "rev-list", detail = "bad object" }
    w.objects.answers.rev_list_count = err(failed)
    open_pr(w)
    eq({ { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes)
    eq({ { need.pr(142) }, {} }, { w.objects.released, w.view.tabs })
  end)

  it("a tab an on_open subscriber closes loads nothing and releases its pin once", function()
    local w = build(world())
    w.review:on_open(function(h)
      w.review:close(h.tab)
    end)
    open_pr(w)
    eq({ need.pr(142) }, w.objects.released)
    eq({ {}, {}, {} }, { w.objects.calls, w.view.log, w.notes })
  end)

  it("AS-027: every flow has a handler: a port's raise surfaces once on the next tick with its traceback, and never unwinds into the caller", function()
    local function broken()
      error("the port broke")
    end
    local starts = {
      open = function(w)
        w.targets.resolve = broken
        w.review:open({ kind = "pr", number = 142 })
      end,
      dispatch = function(w, tab)
        w.session.refresh = broken
        w.review:dispatch(tab, "refresh", panel_ctx(tab))
      end,
      worktree = function(w, tab)
        w.checkouts.create = broken
        w.review:worktree(tab)
      end,
      note_review_work = function(w, tab)
        w.reviewed.record = broken
        w.review:note_review_work(tab)
      end,
      reload_state = function(w, tab)
        w.states[1].reload = broken
        w.review:reload_state(tab)
      end,
      ["the state's subscriber"] = function(w)
        w.view.draw_panel = broken
        w.states[1]:set_threads({})
      end,
      buf_changed = function(w)
        w.branch.on_change = broken
        local bufnr = worktree_buf(w)
        w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one" }, changedtick = 7 }
        w.review:buf_changed(bufnr)
      end,
    }
    for name, start in pairs(starts) do
      local w, tab = opened({ branch = name == "buf_changed" })
      local real, scheduled = vim.schedule, {}
      vim.schedule = function(f)
        scheduled[#scheduled + 1] = f
      end
      local returned, why = pcall(start, w, tab)
      vim.schedule = real
      eq({ true, 1 }, { returned, #scheduled }, name .. ": " .. tostring(why))
      local fine, raised = pcall(scheduled[1])
      eq(false, fine, name)
      truthy(raised:find("the port broke", 1, true) and raised:find("stack traceback", 1, true), name .. ": " .. raised)
    end
  end)
end)
