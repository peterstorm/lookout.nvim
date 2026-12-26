-- Review:dispatch (AD-24, AD-25; FR-030, FR-035, FR-036, FR-037, FR-063, FR-064): the review tab's keys,
-- the views they change (narrowed, interdiff, layout) and R.
-- Driven through the shared world in orchestrator.support.review_world.

local W = require("orchestrator.support.review_world")
local inline, need, repo, result, submit, ok = W.inline, W.need, W.repo, W.result, W.submit, W.ok
local err, sha, MB, BASE, HEAD, C1 = W.err, W.sha, W.MB, W.BASE, W.HEAD, W.C1
local C2, BLOB_A, NOW, OPEN, MERGED, CLOSED = W.C2, W.BLOB_A, W.NOW, W.OPEN, W.MERGED, W.CLOSED
local events_of, pr_target, key, short, asked, world = W.events_of, W.pr_target, W.key, W.short, W.asked, W.world
local texts, has_line, line_where, open_pr, last_shown, attaches_of = W.texts, W.has_line, W.line_where, W.open_pr, W.last_shown, W.attaches_of
local file_ctx, panel_ctx = W.file_ctx, W.panel_ctx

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

  it("a <Space> whose save fails and a reload that fails each say why once at ERROR, and the tab stays open", function()
    local failed = { kind = "local_failed", op = "store", detail = "the lock is held" }
    for _, case in ipairs({
      {
        name = "save",
        run = function(w, tab)
          local saves = 0
          function w.store.save(_, _, _, cb)
            saves = saves + 1
            cb(err(failed))
          end
          w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
          eq(1, saves, "<Space> saves")
        end,
      },
      {
        name = "reload",
        run = function(w, tab)
          w.store.fail_load = failed
          w.review:reload_state(tab)
          eq(2, w.store.loads, "the reload reads the store")
        end,
      },
    }) do
      local w = world()
      local tab = open_pr(w)
      eq({}, w.notes, case.name)
      case.run(w, tab)
      eq({ { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes, case.name)
      eq({}, w.view.closed, case.name)
      truthy(w.review:handle(tab) ~= nil, case.name .. ": the review is still open")
    end
  end)

  it("AS-023: a tab closed while <Space> saves runs none of its later effects", function()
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

  it("AS-023, AS-024: gF closed while the working tree's diff is read opens nothing; its tab open, it opens the file once", function()
    for _, closes in ipairs({ true, false }) do
      local w = world()
      local tab = open_pr(w)
      w.g.holding.diff = true
      w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 2 })
      eq({}, w.view.gotos, "the diff is out")
      if closes then
        w.review:close(tab)
      end
      w.g.release()
      eq(closes and {} or { { abs = "/repo/src/a.lua", line = 2 } }, w.view.gotos)
      eq({}, w.notes)
    end
  end)

  it("AS-024: a key pressed twice while the first is out: both answers arrive, and only the later view is drawn", function()
    local w = world()
    local tab = open_pr(w)
    w.g.holding.diff_files = true
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    w.g.release()
    truthy(has_line(w.view.panels[tab], "src/b.lua"), "the whole PR's files stay")
    truthy(not has_line(w.view.panels[tab], "Narrowed"), vim.inspect(texts(w.view.panels[tab])))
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
    truthy(vim.list_contains(asked(w.objects), "diff_files " .. key(C1, C2)), vim.inspect(asked(w.objects)))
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
    truthy(vim.list_contains(asked(w.objects), ("show %s:src/b.lua"):format(HEAD)), vim.inspect(asked(w.objects)))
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

  it("AS-024: an interdiff still out when a commit is narrowed to never draws; not superseded, it does", function()
    for _, superseded in ipairs({ true, false }) do
      local w = world()
      w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
      local answer ---@type lookout.Callback<{ diffs: lookout.FileDiff[], rebased: boolean }>?
      function w.interdiff.compute(_, _, _, _, _, cb)
        answer = cb
      end
      local tab = open_pr(w)
      local before = #w.view.log
      w.review:dispatch(tab, "interdiff", panel_ctx(tab))
      if superseded then
        w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
        truthy(has_line(w.view.panels[tab], "Narrowed"), vim.inspect(texts(w.view.panels[tab])))
      end
      -- the interdiff lists src/b.lua alone, C2 src/a.lua alone: each panel's files name the view they are of
      assert(answer, "Interdiff is asked")(ok({
        diffs = { { path = "src/b.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "b" }, new_lines = { "b1" } } } } },
        rebased = false,
      }))
      local lines = w.view.panels[tab]
      eq(superseded, has_line(lines, "Narrowed"), vim.inspect(texts(lines)))
      eq(superseded, has_line(lines, "src/a.lua"), vim.inspect(texts(lines)))
      local drew = vim.tbl_filter(function(d)
        return d.what == "panel" and (has_line(d.lines, "Interdiff  ") or has_line(d.lines, "src/b.lua"))
      end, vim.list_slice(w.view.log, before + 1))
      eq(not superseded, #drew > 0, "the interdiff draws only when nothing superseded it")
      eq({}, w.notes)
    end
  end)

  it("i after a rebase says the interdiff includes base-branch changes", function()
    local w = world()
    local baseline = { reviewed = C1, commits = 1, rebased = true }
    w.reviewed.ref = { kind = "behind", baseline = baseline }
    w.interdiff_answer = ok({
      diffs = { { path = "src/b.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "b" }, new_lines = { "B" } } } } },
      rebased = true,
    })
    local tab = open_pr(w)
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    eq({ { pr = 142, baseline = baseline, head = HEAD, paths = { "src/a.lua", "src/b.lua", "yarn.lock" } } }, w.interdiff_calls)
    local lines = w.view.panels[tab]
    truthy(has_line(lines, ("Interdiff  %s..%s · rebased since your last look: includes base-branch changes"):format(short(C1), short(HEAD))), vim.inspect(texts(lines)))
    truthy(has_line(lines, "src/b.lua"), vim.inspect(texts(lines)))
    truthy(not has_line(lines, "src/a.lua"), "only the files that changed since")
    eq({}, w.notes)
  end)

  it("i whose Interdiff fails says why once at ERROR, an object_missing too, and the tab stays", function()
    for _, failure in ipairs({
      { kind = "local_failed", op = "diff", detail = "bad object" },
      { kind = "object_missing", sha = C1, pr = 142 },
    }) do
      local w = world()
      w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
      w.interdiff_answer = err(failure)
      local tab = open_pr(w)
      w.review:dispatch(tab, "interdiff", panel_ctx(tab))
      eq(1, #w.interdiff_calls, failure.kind)
      eq({ { msg = result.describe(failure), level = vim.log.levels.ERROR } }, w.notes)
      eq({}, w.view.closed, failure.kind)
      truthy(w.review:handle(tab) ~= nil, failure.kind .. ": the review is still open")
      w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
      eq("src/b.lua", last_shown(w).file.path, failure.kind .. ": the files stay readable")
    end
  end)

  it("FR-074: a commit two reads of one open miss is said once, and two commits are each said", function()
    local function missing(sha)
      return { kind = "object_missing", sha = sha, pr = 142 }
    end
    local function line(sha)
      return { msg = result.describe(missing(sha)), level = vim.log.levels.ERROR }
    end
    local w = world()
    w.reviewed.read_answer = err(missing(HEAD)) -- the reviewed head's read, then the files'
    w.objects.diff_files_error = missing(HEAD)
    open_pr(w)
    eq({ line(HEAD) }, w.notes)

    w = world()
    w.reviewed.read_answer = err(missing(HEAD))
    w.objects.diff_files_error = missing(MB)
    open_pr(w)
    eq({ line(HEAD), line(MB) }, w.notes)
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
