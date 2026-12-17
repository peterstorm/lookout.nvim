-- Review:open (AD-20, AD-24, AD-25; FR-030, FR-033, FR-035, FR-036, FR-037, FR-038, FR-039, FR-040, FR-010):
-- resolving, loading and showing a review tab, placing its drafts and notes.
-- Driven through the shared world in orchestrator.support.review_world.

local W = require("orchestrator.support.review_world")
local inline, need, repo, result, review_doc, ok = W.inline, W.need, W.repo, W.result, W.review_doc, W.ok
local err, sha, MB, BASE, HEAD, LOCAL = W.err, W.sha, W.MB, W.BASE, W.HEAD, W.LOCAL
local C1, C2, NOW, OPEN, MERGED, pr_target = W.C1, W.C2, W.NOW, W.OPEN, W.MERGED, W.pr_target
local key, short, asked, show_reads, world, texts = W.key, W.short, W.asked, W.show_reads, W.world, W.texts
local has_line, open_pr, last_shown, branch_world, file_ctx, panel_ctx = W.has_line, W.open_pr, W.last_shown, W.branch_world, W.file_ctx, W.panel_ctx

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
