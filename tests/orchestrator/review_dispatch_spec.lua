-- Review:dispatch (AD-24, AD-25; FR-030, FR-035, FR-036, FR-037, FR-063, FR-064): the review tab's keys,
-- the views they change (narrowed, interdiff, layout) and R.
-- Driven through the shared world in orchestrator.support.review_world.

local patch = require("support.patch")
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

  it("AS-023: a tab closed while <Space> saves draws and opens nothing more, but the head is recorded: the mark is stored", function()
    local w = world()
    local tab = open_pr(w)
    w.g.holding.save = true
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    local shown, draws = #w.view.shown, w.view.draws -- the mark itself is drawn at once
    w.review:close(tab)
    w.g.release()
    eq(draws, w.view.draws)
    eq(shown, #w.view.shown)
    eq({ { pr = 142, head = HEAD, old = nil } }, w.reviewed.records)
    eq({}, w.notes)
  end)

  it("a tab closed while a mark is taken back records nothing: that is no review work", function()
    local w = world()
    w.reviewed.record_answer = err({ kind = "local_failed", op = "update_ref", detail = "cannot lock ref" })
    local tab = open_pr(w)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua")) -- its record fails, so the next work owes one
    eq(1, #w.reviewed.records)
    w.g.holding.save = true
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    w.review:close(tab)
    w.g.release()
    eq(1, #w.reviewed.records)
  end)

  it("a tab closed while <Space> saves is told once when that save fails, and records nothing", function()
    local w = world()
    local failed = { kind = "local_failed", op = "store.save", detail = "disk full" }
    local tab, answer = open_pr(w), nil
    function w.store.save(_, _, _, cb)
      answer = cb
    end
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    w.review:close(tab)
    eq({}, w.notes)
    answer(err(failed))
    eq({ { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes)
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
    w.view.pane_line = 3
    w.review:dispatch(tab, "toggle_layout", { tab = tab, buf_kind = "object", line = 3 })
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq(5, last_shown(w).line, "the next change after the pane's line 3")

    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    eq("src/b.lua", last_shown(w).file.path)
    eq(nil, last_shown(w).line, "a file not yet shown opens as before")
  end)

  it("AS-024: <CR> on a file the pane still has from another view opens it in this one, at no line of the other's", function()
    local w = world()
    w.objects.files[MB]["src/a.lua"] = { "one", "two", "three", "four", "five" }
    w.objects.files[HEAD]["src/a.lua"] = { "one", "TWO", "three", "four", "FIVE" }
    local tab = open_pr(w)
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq(2, last_shown(w).line, "precondition: walking the whole PR's changes")
    w.g.holding.show = true
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    local function open_again()
      w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
      return { last_shown(w).file.sha, last_shown(w).line }
    end
    eq({ HEAD, 2 }, open_again(), "the commit's file is still being read")
    w.g.release()
    eq({ C2 }, { last_shown(w).file.sha, last_shown(w).line }, "opened as the commit left it, at no line")
    eq({ C2, 2 }, open_again(), "and then walked")
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    eq({ HEAD, 5 }, open_again(), "widened again, the pane is on the whole PR's file: walked at once")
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

  -- The pane's real file is the PR head's src/a.lua with two lines added above it.
  local private = "/common/lookout/worktrees/r-142"
  for _, case in ipairs({
    { name = "the user's checkout opens the cursor's own line, unsaved edits and all", root = "/repo", disk = {}, goes = 4 },
    { name = "a private worktree goes back to the version's line, then to the user's working tree", root = private,
      disk = { { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "w" } } }, goes = 3 },
  }) do
    it("gF in the real file of " .. case.name, function()
      local w = world()
      if case.root ~= private then
        w.head = { kind = "branch", name = "feature/auth", oid = HEAD }
      end
      local tab = open_pr(w)
      if case.root == private then
        w.worktrees = { { dir = private, head = HEAD } }
        w.review:worktree(tab)
      end
      eq(case.root .. "/src/a.lua", last_shown(w).file.abs, "precondition: the pane shows the real file")
      local bufnr = W.worktree_buf(w)
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "x", "y", "one", "TWO", "three" }, changedtick = 1 }
      w.objects.diffs[key(HEAD, nil)] = { { path = "src/a.lua", status = "M", binary = false, hunks = case.disk } }
      w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "worktree", line = 4 })
      eq({ { abs = "/repo/src/a.lua", line = case.goes } }, w.view.gotos)
    end)
  end

  ---#142's src/a.lua side by side, the head having two lines more on top; answers the tab and the base's buffer.
  local function split_pr(w)
    w.objects.files[HEAD]["src/a.lua"] = { "h1", "h2", "one", "TWO", "three" }
    local tab = open_pr(w)
    w.review:dispatch(tab, "toggle_layout", { tab = tab, buf_kind = "object", line = 1 })
    eq("split", last_shown(w).layout)
    return tab, w.keys.attached[#w.keys.attached].bufnr
  end

  it("a key pressed in the split's base window acts at the head's line: gF there, and <CR> goes on from it", function()
    local w = world()
    local tab, base = split_pr(w)
    w.review:dispatch(tab, "goto_worktree", { tab = tab, bufnr = base, buf_kind = "object", line = 3 })
    eq({ { abs = "/repo/src/a.lua", line = 5 } }, w.view.gotos, "the base's line 3 is the head's line 5")
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq(1, last_shown(w).line, "no change after line 5: the first")
  end)

  it("gx in the split's base window opens the base's page, at the base's line and its path there", function()
    local w = world()
    local span = key(MB, HEAD)
    w.objects.changes[span][1] = { path = "src/a.lua", previous_path = "src/was.lua", status = "R", blob = W.BLOB_A }
    w.objects.files[MB]["src/was.lua"] = { "one", "two", "three" }
    local tab, base = split_pr(w)
    w.review:dispatch(tab, "browse", { tab = tab, bufnr = base, buf_kind = "object", line = 3 })
    w.review:dispatch(tab, "browse", { tab = tab, bufnr = base - 1, buf_kind = "object", line = 5 })
    eq({
      "https://github.com/o/r/blob/" .. MB .. "/src/was.lua#L3",
      "https://github.com/o/r/blob/" .. HEAD .. "/src/a.lua#L5",
    }, w.urls)
  end)

  it("gx on a file the head lacks opens the base's page, in the pane and in the panel", function()
    local w = world()
    w.objects.changes[key(MB, HEAD)] = { { path = "src/a.lua", status = "D" } }
    local tab = open_pr(w)
    eq(true, last_shown(w).file.deleted)
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "object", line = 1 })
    w.review:dispatch(tab, "browse", file_ctx(tab, "src/a.lua"))
    local page = "https://github.com/o/r/blob/" .. MB .. "/src/a.lua"
    eq({ page, page }, w.urls)
  end)

  describe("in a branch review", function()
    ---The branch review's tab: src/a.lua at HEAD is `one TWO three`; the working tree has two lines more on top.
    local function branch_tab(w)
      w.objects.files[W.LOCAL] = { ["src/a.lua"] = { "one", "TWO", "three" } }
      w.objects.diffs[key(W.LOCAL, nil)] = { { path = "src/a.lua", status = "M", binary = false, hunks = {} } }
      w.new():open({ kind = "default" })
      local bufnr = W.worktree_buf(w)
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "x", "y", "one", "TWO", "three" }, changedtick = 1 }
      return w.view.tabs[1], bufnr
    end

    it("gx names the line of the last commit the working tree's line is", function()
      local w = W.branch_world()
      local tab = branch_tab(w)
      w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "worktree", line = 4 })
      w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "hunk", path = "src/a.lua", line = 2 } })
      local page = "https://github.com/o/r/blob/" .. W.LOCAL .. "/src/a.lua#L2"
      eq({ page, page }, w.urls)
      eq({}, w.notes)
    end)

    it("gx on a file no commit has yet says so and opens nothing; one renamed since the commit opens at its path there", function()
      local w = W.branch_world()
      local tab = branch_tab(w)
      w.objects.diffs[key(W.LOCAL, nil)] = { { path = "src/a.lua", status = "A", binary = false, hunks = {} } }
      w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "worktree", line = 4 })
      eq({}, w.urls)
      eq({ { msg = "lookout: src/a.lua is in no commit yet, so GitHub has no page for it", level = vim.log.levels.WARN } }, w.notes)
      w.objects.files[W.LOCAL] = { ["src/was.lua"] = { "one", "TWO", "three" } }
      w.objects.diffs[key(W.LOCAL, nil)] = { { path = "src/a.lua", old_path = "src/was.lua", status = "R", binary = false, hunks = {} } }
      w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "worktree", line = 4 })
      eq({ "https://github.com/o/r/blob/" .. W.LOCAL .. "/src/was.lua#L2" }, w.urls)
    end)

    it("gx whose commit cannot be read says why and opens nothing", function()
      local w = W.branch_world()
      local tab = branch_tab(w)
      w.objects.files[W.LOCAL] = {}
      w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "worktree", line = 4 })
      eq({}, w.urls)
      eq(1, #w.notes)
      eq(vim.log.levels.ERROR, w.notes[1].level)
    end)

    it("gF on a file that is no longer on disk says so instead of opening an empty one", function()
      local w = W.branch_world()
      local tab = branch_tab(w)
      w.view.absent["/repo/src/a.lua"] = true
      w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "worktree", line = 1 })
      eq({}, w.view.gotos)
      eq({ { msg = "lookout: src/a.lua is not in the working tree", level = vim.log.levels.WARN } }, w.notes)
    end)
  end)

  it("gF on a file the narrowed view leaves out opens nothing", function()
    local w = world()
    local tab = open_pr(w, { path = "src/b.lua", line = 1 })
    w.g.holding.show = true
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq("src/b.lua", last_shown(w).file.path, "the commit's file is being read: the pane still shows the full view's")
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 1 })
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "hunk", path = "src/b.lua", line = 1 } })
    eq({}, w.view.gotos)
    eq({}, w.notes)
  end)

  it("gF after narrowing translates the shown file's lines from the commit they were read at", function()
    local w = world()
    w.objects.files[HEAD]["src/a.lua"] = { "h0", "one", "TWO", "three" }
    local tab = open_pr(w)
    w.g.holding.show = true
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq(HEAD, last_shown(w).file.sha, "the commit's file is being read: the pane still shows the PR head's")
    -- the working tree is the PR head: nothing changed from HEAD, `h0` added from C2
    w.objects.diffs[key(C2, nil)] = {
      { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "h0" } } } },
    }
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 3 })
    w.g.release()
    eq(C2, last_shown(w).file.sha, "now the commit's")
    w.review:dispatch(tab, "goto_worktree", { tab = tab, buf_kind = "object", line = 3 })
    eq({ { abs = "/repo/src/a.lua", line = 3 }, { abs = "/repo/src/a.lua", line = 4 } }, w.view.gotos)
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

  it("group.gx-line: gx in a real file that moved on names the line of the PR's head the cursor's line is", function()
    local w = world()
    w.head = { kind = "branch", name = "feature/auth", oid = HEAD }
    local tab = open_pr(w)
    eq("/repo/src/a.lua", last_shown(w).file.abs, "precondition: the pane shows the real file")
    local bufnr = W.worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "x", "y", "one", "TWO", "three" }, changedtick = 1 }
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "worktree", line = 4 })
    eq({ "https://github.com/o/r/blob/" .. HEAD .. "/src/a.lua#L2" }, w.urls)
  end)

  it("group.gx-line: gx after narrowing names the commit the pane's file was read at, and the panel's file the view's", function()
    local w = world()
    local tab = open_pr(w, { path = "src/b.lua", line = 1 })
    w.g.holding.show = true
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq(HEAD, last_shown(w).file.sha, "precondition: the commit's file is being read, the pane still shows the PR head's")
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "object", line = 2 })
    w.review:dispatch(tab, "browse", file_ctx(tab, "src/a.lua"))
    w.g.release()
    w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "object", line = 2 })
    eq({
      "https://github.com/o/r/blob/" .. HEAD .. "/src/b.lua#L2",
      "https://github.com/o/r/blob/" .. C2 .. "/src/a.lua",
      "https://github.com/o/r/blob/" .. C2 .. "/src/a.lua#L2",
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
    eq({ need.pr(142) }, w.objects.released)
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
    eq(1, #w.objects.released, "a second close does nothing")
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
    eq(1, #w.objects.released, "the tab keeps one pin")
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
    eq(1, #w.objects.released, "the tab keeps one pin")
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

  it("R on a pushed head whose files cannot be read shows nothing of the old one: the header, an empty pane; the next R brings the file back", function()
    local w = world()
    local tab = open_pr(w, { path = "yarn.lock", line = 1 })
    local NEW = sha(0x77)
    w.objects.bases[key(BASE, NEW)] = MB
    w.objects.changes[key(MB, NEW)] = w.objects.changes[key(MB, HEAD)]
    w.objects.files[NEW] = w.objects.files[HEAD]
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
    w.targets.answers[3] = w.targets.answers[2]
    local why = { kind = "local_failed", op = "diff_files", detail = "timed out" }
    w.objects.diff_files_error = why
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq({ tab }, w.view.cleared)
    eq({ { msg = result.describe(why), level = vim.log.levels.ERROR } }, w.notes)
    truthy(not has_line(w.view.panels[tab], "src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
    eq(NEW, w.review:handle(tab).target.pr.head_oid)
    for _, action in ipairs({ "browse", "goto_worktree", "toggle_layout" }) do
      w.review:dispatch(tab, action, { tab = tab, buf_kind = "object", line = 2 })
    end
    eq({ {}, {}, 1 }, { w.urls, w.view.gotos, #w.notes }, "no key acts on what is gone")

    w.objects.diff_files_error = nil
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq({ "yarn.lock", NEW }, { last_shown(w).file.path, last_shown(w).file.sha })
    eq({ tab }, w.view.cleared, "once")
  end)

  it("a commit's files answered after R found a pushed head that cannot be read change and say nothing", function()
    local defects = {}
    local function surface(raised)
      defects[#defects + 1] = raised
    end
    patch.with_patched(patch.field(require("lookout.async"), "surface", surface), function()
      local w = world()
      local tab = open_pr(w)
      w.g.holding.diff_files = true
      w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
      w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = sha(0x77) }))
      w.objects.answers.merge_base = function()
        return err({ kind = "local_failed", op = "merge_base", detail = "timed out" })
      end
      w.review:dispatch(tab, "refresh", panel_ctx(tab))
      eq(1, #w.notes, vim.inspect(w.notes))
      local before = texts(w.view.panels[tab])
      truthy(not has_line(w.view.panels[tab], "src/a.lua"), vim.inspect(before))
      w.g.release()
      eq({ {}, 1, before }, { defects, #w.notes, texts(w.view.panels[tab]) })
    end)
  end)

  it("R on a pushed head: the handle names the new head only once the placements are on it, as the pane still shows the old", function()
    local w = world()
    local tab = open_pr(w)
    local NEW = sha(0x77)
    w.objects.bases[key(BASE, NEW)] = MB
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
    w.g.holding.merge_base = true
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(HEAD, w.review:handle(tab).target.pr.head_oid)
    w.g.release()
    eq(NEW, w.review:handle(tab).target.pr.head_oid)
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
    eq({}, w.objects.released, "the tab's one pin is kept")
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

  ---Opens PR #142 with C1 as the last-reviewed head and `diffs` changed since, and `i`s it.
  local function since_last_look(w, diffs)
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
    w.interdiff_answer = ok({ diffs = diffs, rebased = false })
    local tab = open_pr(w)
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    return tab
  end

  local ONE_LINE = { { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "b0" }, new_lines = { "b1" } } }

  it("group.interdiff-entry: i on a file the PR adds, already there at the reviewed head, shows only its change since", function()
    local w = world()
    w.objects.files[C1]["src/b.lua"] = { "b0", "b2" }
    local tab = since_last_look(w, { { path = "src/b.lua", status = "M", binary = false, hunks = ONE_LINE } })
    local rows = vim.tbl_filter(function(text)
      return text:find("src/b.lua", 1, true) ~= nil
    end, texts(w.view.panels[tab]))
    eq(1, #rows, vim.inspect(rows))
    truthy(rows[1]:find("M src/b.lua", 1, true), rows[1])
    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    eq({ "b0", "b2" }, last_shown(w).file.base_lines, "the file at the reviewed head")
    eq({ "b1", "b2" }, last_shown(w).file.lines)
    eq({}, w.notes)
  end)

  for _, case in ipairs({
    { name = "before the reviewed head is read there under its new path", at = "src/b.lua", status = "M" },
    { name = "since is read there under its old one", at = "src/was.lua", status = "R", old_path = "src/was.lua" },
  }) do
    it("group.interdiff-entry: i on a file renamed " .. case.name, function()
      local w = world()
      w.objects.changes[key(MB, HEAD)][2] = { path = "src/b.lua", status = "R", previous_path = "src/was.lua", blob = W.BLOB_B }
      w.objects.files[MB]["src/was.lua"] = { "b00", "b2" }
      w.objects.files[C1][case.at] = { "b0", "b2" }
      local tab = since_last_look(w, { { path = "src/b.lua", old_path = case.old_path, status = case.status, binary = false, hunks = ONE_LINE } })
      w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
      eq({}, w.notes)
      eq({ C1, { "b0", "b2" } }, { last_shown(w).file.base, last_shown(w).file.base_lines })
    end)
  end

  it("group.interdiff-entry: i on a file deleted at the reviewed head and back since shows it as new", function()
    local w = world()
    local tab = since_last_look(w, { { path = "src/a.lua", status = "A", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 3, old_lines = {}, new_lines = { "one", "TWO", "three" } } } } })
    w.objects.files[C1]["src/a.lua"] = nil
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq({}, w.notes)
    eq({}, last_shown(w).file.base_lines)
  end)

  it("AS-024: an interdiff still out when a commit is narrowed to never draws; not superseded, it does", function()
    for _, superseded in ipairs({ true, false }) do
      local w = world()
      w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
      local answer ---@type lookout.Callback<{ diffs: lookout.FileDiff[], rebased: boolean }>?
      function w.interdiff.compute(_, _, _, _, _, cb)
        answer = cb
      end
      w.objects.files[C1]["src/b.lua"] = { "b", "b2" }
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
    w.objects.files[C1]["src/b.lua"] = { "b", "b2" }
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

-- group.view-after-load ----------------------------------------------------------------------------------

describe("group.view-after-load: narrow, widen and interdiff change the view with the files read for it", function()
  local failed = { kind = "local_failed", op = "diff_files", detail = "bad object" }
  local said = { { msg = result.describe(failed), level = vim.log.levels.ERROR } }

  local function commit_ctx(tab, commit)
    return { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = commit } }
  end

  it("a commit whose files cannot be read leaves the whole review as it was, and the same key tries again", function()
    local w = world()
    local tab = open_pr(w)
    local before, draws = texts(w.view.panels[tab]), w.view.draws
    w.objects.diff_files_error = failed
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    eq(said, w.notes)
    eq(before, texts(w.view.panels[tab]), "the panel still shows the whole PR")
    eq(draws, w.view.draws, "nothing changed: nothing is redrawn")
    w.review:reload_state(tab)
    eq(before, texts(w.view.panels[tab]), "a later redraw names the view whose files it lists")
    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    eq({ "src/b.lua", HEAD }, { last_shown(w).file.path, last_shown(w).file.sha }, "the files stay the whole PR's")

    w.objects.diff_files_error = nil
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    truthy(has_line(w.view.panels[tab], "Narrowed to " .. short(C2)), vim.inspect(texts(w.view.panels[tab])))
    eq(said, w.notes)
  end)

  it("a commit whose files cannot be read inside another commit's view keeps that commit's files", function()
    local w = world()
    local tab = open_pr(w)
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    local before = texts(w.view.panels[tab])
    w.objects.diff_files_error = failed
    w.review:dispatch(tab, "open", commit_ctx(tab, C1))
    eq(before, texts(w.view.panels[tab]))
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq(C2, last_shown(w).file.sha, "the file is C2's, as the panel says")
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "src/b.lua"), "<BS> still widens")
  end)

  it("while a commit's files are read, a redraw still shows the view it had", function()
    local w = world()
    local tab = open_pr(w)
    local before = texts(w.view.panels[tab])
    w.g.holding.diff_files = true
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    w.review:reload_state(tab)
    eq(before, texts(w.view.panels[tab]))
    w.g.release()
    truthy(has_line(w.view.panels[tab], "Narrowed to " .. short(C2)), vim.inspect(texts(w.view.panels[tab])))
    truthy(not has_line(w.view.panels[tab], "src/b.lua"), "the commit's files with its view")
  end)

  it("the same commit pressed twice while its files are read reads them once", function()
    local w = world()
    local tab = open_pr(w)
    w.g.holding.diff_files = true
    local reads = #w.objects.named("diff_files")
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    eq(reads + 1, #w.objects.named("diff_files"))
    w.g.release()
    truthy(has_line(w.view.panels[tab], "Narrowed to " .. short(C2)), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("an interdiff that cannot be computed leaves the whole review as it was, and i tries again", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
    w.interdiff_answer = err(failed)
    local tab = open_pr(w)
    local before = texts(w.view.panels[tab])
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    eq(said, w.notes)
    w.review:reload_state(tab)
    eq(before, texts(w.view.panels[tab]), "no interdiff header over the whole PR's files")

    w.interdiff_answer = ok({ diffs = { w.objects.diffs[key(MB, HEAD)][1] }, rebased = false })
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    eq(2, #w.interdiff_calls, "i asks again")
    truthy(has_line(w.view.panels[tab], "Interdiff  "), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("a view key on a review whose files could not be read changes nothing", function()
    local w = world()
    w.objects.diff_files_error = failed
    local tab = open_pr(w)
    local before = texts(w.view.panels[tab])
    w.objects.diff_files_error = nil
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    w.review:reload_state(tab)
    eq(before, texts(w.view.panels[tab]))
  end)

  it("an interdiff that fails after a later view superseded it says nothing", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
    local answer ---@type lookout.Callback<any>?
    function w.interdiff.compute(_, _, _, _, _, cb)
      answer = cb
    end
    local tab = open_pr(w)
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    w.review:dispatch(tab, "open", commit_ctx(tab, C2))
    local before = texts(w.view.panels[tab])
    assert(answer, "Interdiff is asked")(err(failed))
    eq({}, w.notes)
    eq(before, texts(w.view.panels[tab]))
  end)
end)

-- group.pane-follows ---------------------------------------------------------------------------------------

describe("group.pane-follows: the pane shows the view it is beside", function()
  local function narrow(w, tab, commit)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = commit } })
  end

  ---The pane's file: its path and the commit it was read at.
  local function pane(w)
    return { last_shown(w).file.path, last_shown(w).file.sha }
  end

  ---The Neovim calls since `from`: "panel", or the file shown.
  local function drew(w, from)
    return vim.tbl_map(function(d)
      return d.what == "panel" and "panel" or d.file.path
    end, vim.list_slice(w.view.log, from + 1))
  end

  ---The world with a second commit that changes every file of the PR.
  local function whole_in_one_commit()
    local w = world()
    w.objects.changes[key(C1, C2)] = w.objects.changes[key(MB, HEAD)]
    w.objects.files[C1] = w.objects.files[MB]
    w.objects.files[C2] = w.objects.files[HEAD]
    return w
  end

  it("narrowing keeps the file the commit changed, as the commit left it, and <BS> brings back the whole PR's", function()
    local w = world()
    local tab = open_pr(w)
    local before = #w.view.log
    narrow(w, tab, C2)
    eq({ "src/a.lua", C2 }, pane(w))
    eq({ C1, nil }, { last_shown(w).file.base, last_shown(w).line }, "its own diff, at no line asked for: the pane keeps the cursor on its code")
    eq({ "panel", "src/a.lua" }, drew(w, before), "the panel does not wait for the file")
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    eq({ "src/a.lua", HEAD }, pane(w))
    eq(MB, last_shown(w).file.base)
    eq({ {}, {} }, { w.notes, w.view.cleared })
  end)

  it("a file the commit left alone gives way to the commit's first", function()
    local w = world()
    local tab = open_pr(w, { path = "src/b.lua", line = 2 })
    narrow(w, tab, C2)
    eq({ "src/a.lua", C2 }, pane(w))
    eq(nil, last_shown(w).line)
    eq({}, w.notes)
  end)

  it("the interdiff shows the file as it changed since the last look, and <BS> the whole PR's again", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 1, rebased = false } }
    w.interdiff_answer = ok({ diffs = { w.objects.diffs[key(MB, HEAD)][1] }, rebased = false })
    local tab = open_pr(w, { path = "src/b.lua", line = 1 })
    w.review:dispatch(tab, "interdiff", panel_ctx(tab))
    eq({ "src/a.lua", HEAD }, pane(w))
    eq(C1, last_shown(w).file.base)
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    eq({ "src/a.lua", HEAD }, pane(w))
    eq(MB, last_shown(w).file.base)
  end)

  it("a view with no file to open empties the pane, and widening brings back the file it had", function()
    for _, only in ipairs({ "nothing", "a lockfile, collapsed" }) do
      local w = world()
      w.objects.changes[key(C1, C2)] = only ~= "nothing" and { { path = "yarn.lock", status = "M", blob = sha(0xb7) } } or {}
      w.objects.diffs[key(C1, C2)] = {}
      local tab = open_pr(w, { path = "src/b.lua", line = 2 })
      local shown = #w.view.shown
      narrow(w, tab, C2)
      eq({ { tab }, shown }, { w.view.cleared, #w.view.shown }, only)
      w.review:dispatch(tab, "browse", { tab = tab, buf_kind = "object", line = 2 })
      eq({}, w.urls, "no key acts on the file that is gone")
      w.review:dispatch(tab, "widen", panel_ctx(tab))
      eq({ "src/b.lua", HEAD }, pane(w), only)
      eq({}, w.notes)
    end
  end)

  it("a file that cannot be read is said once and leaves the pane as it was; <CR> on it tries again", function()
    local w = world()
    local kept = w.objects.files[C2]
    w.objects.files[C2] = {}
    local tab = open_pr(w)
    narrow(w, tab, C2)
    eq(1, #w.notes, vim.inspect(w.notes))
    eq({ "src/a.lua", HEAD }, pane(w))
    truthy(has_line(w.view.panels[tab], "Narrowed to " .. short(C2)), "the view was entered: its files were read")
    w.objects.files[C2] = kept
    w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
    eq({ "src/a.lua", C2 }, pane(w))
    eq(1, #w.notes)
  end)

  it("a file still being read when the view changes is the one the pane follows to", function()
    local w = whole_in_one_commit()
    local tab = open_pr(w)
    w.g.holding.show = true
    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    narrow(w, tab, C2)
    local shown = #w.view.shown
    w.g.release()
    eq({ "src/b.lua", C2 }, pane(w))
    eq(shown + 1, #w.view.shown, "the whole PR's is never shown")
  end)

  it("a file a later key opens wins over the one the view brings, and a later view over an earlier", function()
    local w = whole_in_one_commit()
    local tab = open_pr(w)
    w.g.holding.show = true
    narrow(w, tab, C2)
    w.review:dispatch(tab, "open", file_ctx(tab, "src/b.lua"))
    local shown = #w.view.shown
    w.g.release()
    eq({ shown + 1, "src/b.lua", C2 }, { #w.view.shown, unpack(pane(w)) })

    w.g.holding.show = true
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    narrow(w, tab, C2)
    w.g.release()
    eq({ shown + 2, "src/b.lua", C2 }, { #w.view.shown, unpack(pane(w)) }, "the whole PR's never shows beside the commit's panel")
  end)

  it("R at the same head reads again the file being opened, at its line, not the one before it", function()
    local w = world()
    local tab = open_pr(w)
    w.g.holding.show = true
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "hunk", path = "src/b.lua", line = 2 } })
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    w.g.release()
    eq({ "src/b.lua", 2 }, { last_shown(w).file.path, last_shown(w).line })
  end)

  it("R on a pushed head that changes no file empties the pane", function()
    local w = world()
    local tab = open_pr(w)
    local NEW = sha(0x77)
    w.objects.bases[key(BASE, NEW)] = MB
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "Files  0/0 viewed"), vim.inspect(texts(w.view.panels[tab])))
    eq({ tab }, w.view.cleared)
  end)
end)

-- <Space> ------------------------------------------------------------------------------------------------

describe("Review:dispatch: <Space>", function()
  it("in a narrowed view marks the file at its blob at the PR's head, so the whole PR shows it viewed too", function()
    local w = world()
    w.objects.changes[key(C1, C2)] = { { path = "src/a.lua", status = "M", blob = sha(0xa9) } } -- C2's own, later changed
    local tab = open_pr(w)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq(BLOB_A, w.store.saves[1].viewed["src/a.lua"].value.blob)
    truthy(has_line(w.view.panels[tab], "✓ M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "✓ M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("whose save fails records nothing and moves nowhere: the pane keeps its file and the panel cursor is back on it", function()
    local w = world()
    local tab = open_pr(w)
    local failed = { kind = "local_failed", op = "store", detail = "the lock is held" }
    local save = w.store.save
    function w.store.save(_, _, _, cb)
      cb(err(failed))
    end
    local shown = #w.view.shown
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq({}, w.reviewed.records, "a mark that is not stored is no review work")
    eq(shown, #w.view.shown, "the next file does not open")
    local last = w.view.log[#w.view.log]
    local row = line_where(last.lines, function(a)
      return a.kind == "file" and a.path == "src/a.lua"
    end)
    eq({ "panel", row }, { last.what, last.cursor })
    -- the tab's document keeps the mark, as it keeps a draft whose save failed: the next save stores both
    truthy(has_line(last.lines, "✓ M src/a.lua"), vim.inspect(texts(last.lines)))
    eq({ { msg = result.describe(failed), level = vim.log.levels.ERROR } }, w.notes)

    w.store.save = save
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/b.lua"))
    eq({ { pr = 142, head = HEAD, old = nil } }, w.reviewed.records, "the next mark saved records the head")
    truthy(w.store.saves[1].viewed["src/a.lua"], "and stores the first")
  end)

  it("whose save fails after a later key opened another file leaves that file and the panel cursor alone", function()
    local w = world()
    local tab = open_pr(w)
    local answer
    function w.store.save(_, _, _, cb)
      answer = cb
    end
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    w.review:dispatch(tab, "open", file_ctx(tab, "yarn.lock"))
    local before = #w.view.log
    assert(answer, "<Space> saves")(err({ kind = "local_failed", op = "store", detail = "the lock is held" }))
    eq("yarn.lock", last_shown(w).file.path)
    for i = before + 1, #w.view.log do
      eq(nil, w.view.log[i].cursor)
    end
  end)
end)

-- gx with no opener --------------------------------------------------------------------------------------

describe("Review:dispatch: gx where nothing opens a URL", function()
  it("says so once at ERROR with the URL, so it can be copied", function()
    local w = world()
    w.no_opener = "vim.ui.open: no handler found (tried `wslview`,\n`explorer.exe`)"
    local tab = open_pr(w)
    w.review:dispatch(tab, "browse", panel_ctx(tab))
    eq({}, w.notes, "a line with no URL opens none")
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "target" } })
    eq(1, #w.notes)
    eq(vim.log.levels.ERROR, w.notes[1].level)
    local msg = w.notes[1].msg
    truthy(msg:find("https://github.com/o/r/pull/142", 1, true) and msg:find("no handler found", 1, true), msg)
    eq(nil, msg:find("\n", 1, true), "one line")
  end)
end)

-- <CR> on a real file that moved on ------------------------------------------------------------------------

describe("Review:dispatch: <CR> walking the changes of a real file that moved on from the PR's head", function()
  it("goes on from the pane's line among the changes the pane drew, asking for the head's line of each", function()
    local w = world()
    w.objects.files[MB]["src/a.lua"] = { "one", "two", "three", "four", "five" }
    w.objects.files[HEAD]["src/a.lua"] = { "one", "TWO", "three", "four", "FIVE" }
    w.head = { kind = "branch", name = "feature/auth", oid = HEAD }
    local show_file = w.view.show_file
    function w.view.show_file(tab, file, layout, line)
      local shown = show_file(tab, file, layout, line)
      -- the user's file has ten lines more on top
      shown.stops = { { line = 12, version = 2 }, { line = 15, version = 5 } }
      shown.line = (line or 1) + 10
      return shown
    end
    local tab = open_pr(w)
    eq({ "worktree", w.objects.files[HEAD]["src/a.lua"] }, { last_shown(w).file.kind, last_shown(w).file.lines })
    local walked = {}
    for _ = 1, 3 do
      w.review:dispatch(tab, "open", file_ctx(tab, "src/a.lua"))
      walked[#walked + 1] = last_shown(w).line
    end
    eq({ 2, 5, 2 }, walked)
  end)
end)

-- R ------------------------------------------------------------------------------------------------------

describe("Review:dispatch: R takes what changed and what was missing", function()
  local NEW_BASE = sha(0xbb)
  local failed = { kind = "local_failed", op = "diff_files", detail = "timed out" }

  it("a PR whose base moved is loaded again, its diff from the new merge base", function()
    local w = world()
    local tab = open_pr(w)
    w.objects.bases[key(NEW_BASE, HEAD)] = C1
    w.objects.changes[key(C1, HEAD)] = { { path = "src/b.lua", status = "A", blob = sha(0xb1) } }
    w.targets.answers[2] = ok(pr_target(OPEN, { base_oid = NEW_BASE }))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "src/b.lua"), vim.inspect(texts(w.view.panels[tab])))
    truthy(not has_line(w.view.panels[tab], "src/a.lua"), "src/a.lua is no change from the new merge base")
  end)

  it("files that could not be read are read again at the same head", function()
    local w = world()
    w.objects.diff_files_error = failed
    local tab = open_pr(w)
    eq(1, #w.notes)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(2, #w.notes, "still failing: said again")
    w.objects.diff_files_error = nil
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    truthy(has_line(w.view.panels[tab], "Files  0/3 viewed"), vim.inspect(texts(w.view.panels[tab])))
    eq("src/a.lua", last_shown(w).file.path)
    eq(2, #w.notes)
  end)

  it("files that could not be read are read again without GitHub too: rate limited, failing, or a branch with no PR", function()
    for name, case in pairs({
      ["rate limited"] = { notes = 1, break_it = function(w)
        w.refresh_answer = err({ kind = "rate_limited", reset_at = NOW + 60 })
      end },
      failing = { notes = 2, break_it = function(w)
        w.targets.answers[2] = err({ kind = "fetch_failed", from = "github", op = "pr", detail = "HTTP 502" })
      end },
      branch = { notes = 1, branch = true, break_it = function() end },
    }) do
      local w = case.branch and W.branch_world() or world()
      w.index = { kind = "fresh", index = { prs = {}, total_open = 0, shown = 0 }, at = NOW, tried_at = NOW }
      w.objects.diff_files_error = failed
      w.new():open(case.branch and { kind = "default" } or { kind = "pr", number = 142 })
      local tab = w.view.tabs[1]
      truthy(not has_line(w.view.panels[tab], "Files"), name)
      w.objects.diff_files_error = nil
      case.break_it(w)
      w.review:dispatch(tab, "refresh", panel_ctx(tab))
      truthy(has_line(w.view.panels[tab], "M src/a.lua"), name .. ": " .. vim.inspect(texts(w.view.panels[tab])))
      eq(case.notes, #w.notes, name .. ": " .. vim.inspect(w.notes))
    end
  end)

  it("the description is the PR's as it is now, on the same head and on a new one", function()
    local NEW = sha(0x77)
    for name, over in pairs({ same = {}, pushed = { head_oid = NEW } }) do
      local w = world()
      w.objects.bases[key(BASE, NEW)] = MB
      local tab = open_pr(w)
      w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 3, action = { kind = "toggle", section = "description" } })
      truthy(has_line(w.view.panels[tab], "Line two"), vim.inspect(texts(w.view.panels[tab])))
      w.targets.answers[2] = ok(pr_target(OPEN, vim.tbl_extend("force", { body = "Rewritten" }, over)))
      w.review:dispatch(tab, "refresh", panel_ctx(tab))
      truthy(has_line(w.view.panels[tab], "Rewritten"), name .. ": " .. vim.inspect(texts(w.view.panels[tab])))
      truthy(not has_line(w.view.panels[tab], "Line two"), name)
    end
  end)
end)

describe("Review:dispatch: R while the review is still loading", function()
  local NEW = sha(0x77)

  ---Holds each head's `diff_files` on its own; answers the function that lets one through.
  local function held_by_head(w)
    local out = {}
    w.g.run = function(name, answer)
      local calls = w.objects.named("diff_files")
      if name == "diff_files" then
        out[calls[#calls].args[2]] = answer
      else
        answer()
      end
    end
    return function(head)
      assert(out[head], "no diff_files of " .. head .. " is out")()
    end
  end

  ---PR #142 pushed to NEW, which changes src/c.lua alone.
  local function pushed(w)
    w.objects.bases[key(BASE, NEW)] = MB
    w.objects.changes[key(MB, NEW)] = { { path = "src/c.lua", status = "A", blob = sha(0xc2) } }
    w.objects.files[NEW] = { ["src/c.lua"] = { "c" } }
    w.targets.answers[2] = ok(pr_target(OPEN, { head_oid = NEW }))
  end

  it("an older head's load that ends last changes nothing, whether it answers or fails", function()
    for _, fails in ipairs({ false, true }) do
      local w = world()
      pushed(w)
      local let = held_by_head(w)
      local tab = open_pr(w)
      w.review:dispatch(tab, "refresh", panel_ctx(tab))
      let(NEW)
      local drawn = texts(w.view.panels[tab])
      truthy(has_line(w.view.panels[tab], "A src/c.lua"), vim.inspect(drawn))
      local log = #w.view.log
      if fails then
        w.objects.diff_files_error = { kind = "local_failed", op = "diff_files", detail = "timed out" }
      end
      let(HEAD)
      eq({ log, {} }, { #w.view.log, w.notes })
      w.review:reload_state(tab)
      eq(drawn, texts(w.view.panels[tab]), "the later head's files stay")
      w.review:dispatch(tab, "open", file_ctx(tab, "src/c.lua"))
      eq({ "src/c.lua", NEW }, { last_shown(w).file.path, last_shown(w).file.sha })
    end
  end)

  it("the same head lets the load that is out finish, and draws once with it", function()
    local w = world()
    local let = held_by_head(w)
    local tab = open_pr(w)
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq(1, #w.objects.named("diff_files"), "the files are read once")
    eq({}, w.view.log)
    let(HEAD)
    truthy(has_line(w.view.panels[tab], "Files  0/3 viewed"), vim.inspect(texts(w.view.panels[tab])))
    eq({}, w.notes)
  end)

  it("of two R, the earlier one's older answer coming last is not taken", function()
    local w = world()
    pushed(w)
    local tab = open_pr(w)
    local waiting = {}
    function w.targets.resolve(_, _, cb)
      waiting[#waiting + 1] = cb
    end
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    local function resolved(over)
      return ok({ target = pr_target(OPEN, over), release = w.objects:pin(need.pr(142)) })
    end
    waiting[2](resolved({ head_oid = NEW }))
    waiting[1](resolved())
    eq({ 3, 2 }, { #w.objects.pins, #w.objects.released }, "the tab keeps one pin")
    eq(NEW, w.review:handle(tab).target.pr.head_oid)
    truthy(has_line(w.view.panels[tab], "A src/c.lua"), vim.inspect(texts(w.view.panels[tab])))
  end)
end)
