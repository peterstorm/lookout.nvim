-- Review:worktree, buf_changed and the branch review over the working tree (AD-22, FR-040, AS-069): the
-- private checkout and the live working tree.
-- Driven through the shared world in orchestrator.support.review_world.

local W = require("orchestrator.support.review_world")
local inline, need, repo, result, review_doc, ok = W.inline, W.need, W.repo, W.result, W.review_doc, W.ok
local err, sha, MB, HEAD, LOCAL, C2 = W.err, W.sha, W.MB, W.HEAD, W.LOCAL, W.C2
local MERGED, pr_target, short, worktree_note, world, texts = W.MERGED, W.pr_target, W.short, W.worktree_note, W.world, W.texts
local has_line, open_pr, last_shown, branch_world, worktree_buf, file_ctx = W.has_line, W.open_pr, W.last_shown, W.branch_world, W.worktree_buf, W.file_ctx
local panel_ctx = W.panel_ctx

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
    local note = worktree_note(3, "check")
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
    local note = worktree_note(3, "check")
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
    local moving = worktree_note(3, "moving")
    local rewritten = worktree_note(1, "rewritten", { id = "n2", snapshot = { "one" } })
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
    local n = worktree_note(3, "check")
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

  it("AS-069: a loaded buffer of a file git does not track (its merge-base read fails) lists nothing more", function()
    local w = branch_world()
    local bufnr = vim.api.nvim_create_buf(false, true)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/untracked.lua", lines = { "u" }, changedtick = 3 }
    w.new():open({ kind = "default" })
    vim.api.nvim_buf_delete(bufnr, { force = true })
    truthy(not has_line(w.view.panels[w.view.tabs[1]], "src/untracked.lua"), "src/untracked.lua is not listed: " .. vim.inspect(texts(w.view.panels[w.view.tabs[1]])))
    eq({}, w.notes)
  end)

  it("AS-069: a loaded buffer git does not report whose merge-base read fails otherwise fails the files with that error: it is not skipped", function()
    local w = branch_world()
    local e = { kind = "worktree_failed", detail = "cannot read the merge base" }
    local show = w.objects.answers.show
    w.objects.answers.show = function(rev, path)
      if path == "src/untracked.lua" then
        return err(e)
      end
      return show(rev, path)
    end
    local bufnr = vim.api.nvim_create_buf(false, true)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/untracked.lua", lines = { "u" }, changedtick = 3 }
    w.new():open({ kind = "default" })
    vim.api.nvim_buf_delete(bufnr, { force = true })
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
    local lines = w.view.panels[w.view.tabs[1]]
    truthy(not has_line(lines, "src/a.lua") and not has_line(lines, "src/untracked.lua"), "no file is listed: " .. vim.inspect(texts(lines)))
    eq(0, #w.view.shown)
  end)

  it("AS-069: a file git reports whose merge-base read fails local_failed fails the files with that error: it is not taken for a new file", function()
    local w = branch_world()
    local e = { kind = "local_failed", op = "git show", detail = "cannot read the merge base" }
    w.objects.answers.show = function()
      return err(e)
    end
    w.new():open({ kind = "default" })
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
    local lines = w.view.panels[w.view.tabs[1]]
    truthy(not has_line(lines, "src/a.lua"), "no file is listed: " .. vim.inspect(texts(lines)))
    eq(0, #w.view.shown)
  end)

  it("AS-069: a renamed file is read at its old path in the merge base, and its content is git's diff laid over those lines", function()
    local w = branch_world()
    local span = W.key(MB, nil)
    w.objects.files[MB]["src/old.lua"] = { "o1", "o2", "o3" }
    w.objects.changes[span] = { { path = "src/new.lua", previous_path = "src/old.lua", status = "R" } }
    w.objects.diffs[span] = {
      { path = "src/new.lua", old_path = "src/old.lua", status = "R", binary = false, hunks = { { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "o2" }, new_lines = { "O2" } } } },
    }
    w.new():open({ kind = "default" })
    eq({}, w.notes)
    local tab = w.view.tabs[1]
    truthy(has_line(w.view.panels[tab], "R src/new.lua ← src/old.lua  +1 −1"), "listed as the rename git reports: " .. vim.inspect(texts(w.view.panels[tab])))
    eq(inline.render({ "o1", "o2", "o3" }, { "o1", "O2", "o3" }), last_shown(w).file.render)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/new.lua"))
    eq(vim.fn.sha256("o1\nO2\no3\n"), w.store.saves[1].viewed["src/new.lua"].value.blob, "viewed at the content I have now")
  end)

  it("FR-107: a note whose code the branch moved since it was written is stored at its new line when the review opens, and listed moved (↷)", function()
    local w = branch_world()
    local n = worktree_note(2, "on three")
    w.store.doc = review_doc.apply(review_doc.empty(repo.review_key(w.branch_target)), { { kind = "put_note", note = n } }, { now = 1, rev_ids = { "r1" } })
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    eq(1, #w.store.saves, "the move is stored, so y copies the note at its new line")
    eq({ first = 3, last = 3 }, w.store.saves[1].notes.n1.value.range)
    truthy(has_line(w.view.panels[tab], "src/a.lua:3 ↷  on three"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("FR-107: a note on its own code when the review opens is stored as it is and listed in place", function()
    local w = branch_world()
    local n = worktree_note(3, "on three")
    w.store.doc = review_doc.apply(review_doc.empty(repo.review_key(w.branch_target)), { { kind = "put_note", note = n } }, { now = 1, rev_ids = { "r1" } })
    w.new():open({ kind = "default" })
    eq(0, #w.store.saves)
    truthy(has_line(w.view.panels[w.view.tabs[1]], "src/a.lua:3  on three"), vim.inspect(texts(w.view.panels[w.view.tabs[1]])))
  end)
end)
