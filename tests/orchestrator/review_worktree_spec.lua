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

  local PRIVATE = "/common/lookout/worktrees/r-142"

  ---Holds what `create` answers; answers the function that lets it through.
  local function held_create(w)
    local answer
    function w.checkouts:create(pr, head, cb)
      w.created[#w.created + 1] = { pr = pr, head = head }
      answer = cb
    end
    w.worktrees = { { dir = PRIVATE, head = HEAD } }
    return function()
      answer(ok({ root = PRIVATE }))
    end
  end

  it("an R taken while the checkout is made keeps what it brought, in the checkout", function()
    local w = world()
    local tab = open_pr(w)
    local let = held_create(w)
    w.review:worktree(tab)
    w.targets.answers[2] = ok(pr_target(W.OPEN, { title = "Retitled" }))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    eq("snapshot", w.review:handle(tab).target.mode.kind, "precondition: R was taken first")
    let()
    local target = w.review:handle(tab).target
    eq({ PRIVATE, "Retitled" }, { target.mode.root, target.pr.title })
    eq(PRIVATE .. "/src/a.lua", last_shown(w).file.abs)
    eq({}, w.notes)
  end)

  it("an R still reading the checkout's divergence when the checkout is taken stays in it", function()
    local w = world()
    w.head = { kind = "branch", name = "main", oid = LOCAL }
    local tab = open_pr(w)
    local let = held_create(w)
    w.review:worktree(tab)
    local facts
    function w.git.facts(cb)
      facts = facts or cb
    end
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    truthy(facts, "precondition: R is reading which checkout the PR is in")
    let()
    eq(PRIVATE, w.review:handle(tab).target.mode.root)
    facts(ok({ toplevel = "/repo", head = w.head }))
    eq(PRIVATE, w.review:handle(tab).target.mode.root)
  end)

  it("a PR R found merged while the checkout is made says so, and offers the checkout for removal", function()
    local w = world()
    local tab = open_pr(w)
    local let = held_create(w)
    w.review:worktree(tab)
    w.targets.answers[2] = ok(pr_target(MERGED))
    w.review:dispatch(tab, "refresh", panel_ctx(tab))
    let()
    eq("merged_pr", w.review:handle(tab).target.kind)
    eq({ { msg = "lookout: PR #142 is no longer open, so it stays out of a private checkout", level = vim.log.levels.WARN } }, w.notes)
    eq({ 142 }, w.released)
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

  it("a file renamed since the merge base is diffed from its old path there when edited", function()
    local w = branch_world()
    local span = W.key(MB, nil)
    w.objects.files[MB]["src/old.lua"] = { "one", "two", "three" }
    w.objects.changes[span] = { { path = "src/a.lua", previous_path = "src/old.lua", status = "R" } }
    w.objects.diffs[span] = { { path = "src/a.lua", old_path = "src/old.lua", status = "R", binary = false, hunks = {} } }
    w.new():open({ kind = "default" })
    w.branch_answer = ok({ diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} }, changes = {} })
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "2", "three" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    eq({ path = "src/a.lua", base_path = "src/old.lua", was = { "one", "two", "three" }, now = { "one", "2", "three" } }, w.branch_calls[1].edit)
    truthy(has_line(w.view.panels[w.view.tabs[1] ], "R src/a.lua ← src/old.lua"), "still the rename")
  end)

  it("edits of one file are taken one after another, each from the content the one before left; of those waiting only the last", function()
    local w = branch_world()
    w.new():open({ kind = "default" })
    local bufnr, held = worktree_buf(w), {}
    function w.branch:on_change(_, edit, _, cb)
      held[#held + 1] = { edit = edit, answer = function()
        cb(ok({ diff = { path = edit.path, status = "M", binary = false, hunks = {} }, changes = {} }))
      end }
    end
    local function edited(line)
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { line }, changedtick = 1 }
      w.review:buf_changed(bufnr)
    end
    edited("first")
    edited("second")
    edited("third")
    eq(1, #held, "the first is still read")
    held[1].answer()
    eq({ "first" }, last_shown(w).file.lines)
    eq(2, #held, "the second gave way to the third")
    eq({ { "first" }, { "third" } }, { held[2].edit.was, held[2].edit.now })
    held[2].answer()
    eq({ "third" }, last_shown(w).file.lines)
    edited("fourth")
    eq({ "third" }, held[3].edit.was, "and the next is taken at once")
  end)

  it("a worktree file still shown while a commit's is read stays the editable file when edited; the narrowed view keeps the commit's diff, and widening shows the edit", function()
    local w = branch_world()
    w.objects.logs[MB .. ".." .. LOCAL] = w.objects.logs[MB .. ".." .. HEAD]
    w.new():open({ kind = "default" })
    local tab = w.view.tabs[1]
    eq("worktree", last_shown(w).file.kind)
    local bufnr = worktree_buf(w)
    w.g.holding.show = true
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
    w.g.release()
    eq({ "object", C2 }, { last_shown(w).file.kind, last_shown(w).file.sha }, "the commit's file, once read")
    local shown = #w.view.shown
    w.review:buf_changed(bufnr)
    eq(shown, #w.view.shown, "an edit of the file the pane left draws nothing in it")
    w.review:dispatch(tab, "widen", panel_ctx(tab))
    eq({ "worktree", { "one", "new", "two", "three" } }, { last_shown(w).file.kind, last_shown(w).file.lines })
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

-- Checkouts that do not hold the PR (FR-039, FR-040) -----------------------------------------------------------

describe("Review: the checkout an open PR is reviewed in", function()
  it("a private checkout git does not list, or lists without a commit, is one worktree_failed naming it, and the snapshot stays", function()
    local root = "/common/lookout/worktrees/r-142"
    for name, listed in pairs({ ["not listed"] = { { dir = "/repo", head = HEAD } }, ["no commit"] = { { dir = root } } }) do
      local w = world()
      local tab = open_pr(w)
      w.worktrees = listed
      w.review:worktree(tab)
      eq("alice → main · ✓ checks · snapshot", texts(w.view.panels[tab])[2], name)
      eq(1, #w.notes, name .. ": " .. vim.inspect(w.notes))
      eq(vim.log.levels.ERROR, w.notes[1].level)
      truthy(w.notes[1].msg:find(root, 1, true), w.notes[1].msg)
    end
  end)

  it("a PR from another repository is not in a branch that only shares its name: a snapshot unless the branch holds all of it", function()
    local fork = { cross_repository = true, head_ref = "feature/auth" }
    for _, case in ipairs({
      { name = "unrelated work", over = fork, pr_only = 3, byline = "snapshot" },
      { name = "the PR's head with my commits on top", over = fork, pr_only = 0, byline = "checked out" },
      { name = "my own repository's branch, behind", over = { head_ref = "feature/auth" }, pr_only = 3, byline = "checked out" },
    }) do
      local w = world()
      w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
      w.targets.answers.default = ok(pr_target(nil, case.over))
      w.objects.counts[W.key(LOCAL, HEAD)] = case.pr_only
      w.objects.counts[W.key(HEAD, LOCAL)] = 2
      local tab = open_pr(w)
      eq("alice → main · ✓ checks · " .. case.byline, texts(w.view.panels[tab])[2], case.name)
      eq(case.byline == "snapshot" and "object" or "worktree", last_shown(w).file.kind, case.name)
    end
  end)
end)

-- The files of a branch review --------------------------------------------------------------------------------

describe("Review: a branch review's files as they are now", function()
  ---Opens the branch review of `w` with `buffers` (path → lines) loaded; answers its tab.
  local function open_with(w, buffers)
    local bufs = {}
    for path, lines in pairs(buffers) do
      local bufnr = vim.api.nvim_create_buf(false, true)
      bufs[#bufs + 1] = bufnr
      w.view.snapshots[bufnr] = { bufnr = bufnr, path = path, lines = lines, changedtick = 3 }
    end
    w.new():open({ kind = "default" })
    for _, bufnr in ipairs(bufs) do
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
    return w.view.tabs[1]
  end

  ---The blob <Space> on `path` marks it viewed at.
  local function marked(w, tab, path)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, path))
    return w.store.saves[#w.store.saves].viewed[path].value.blob
  end

  local SPAN = W.key(MB, nil)

  it("a binary file is viewed at its bytes on disk, and shows changed once they are others", function()
    local w = branch_world()
    w.objects.files[MB]["img/a.png"] = { "old" }
    table.insert(w.objects.changes[SPAN], 1, { path = "img/a.png", status = "M" })
    table.insert(w.objects.diffs[SPAN], 1, { path = "img/a.png", status = "M", binary = true, hunks = {} })
    w.disk["/repo/img/a.png"] = "\137PNG\1one"
    local tab = open_with(w, {})
    eq(vim.fn.sha256("\137PNG\1one"), marked(w, tab, "img/a.png"))
    truthy(has_line(w.view.panels[tab], "✓ M img/a.png"), vim.inspect(texts(w.view.panels[tab])))

    w.review:dispatch(tab, "open", file_ctx(tab, "img/a.png"))
    w.disk["/repo/img/a.png"] = "\137PNG\1two"
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "img/a.png", lines = { "\137PNG" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    truthy(has_line(w.view.panels[tab], "• M img/a.png"), vim.inspect(texts(w.view.panels[tab])))
    eq({}, w.branch_calls, "its buffer's lines are not its content: no diff of them")
    eq({}, w.notes)
  end)

  it("a binary file that cannot be read from disk fails the files with why", function()
    local w = branch_world()
    w.objects.changes[SPAN] = { { path = "img/a.png", status = "A" } }
    w.objects.diffs[SPAN] = { { path = "img/a.png", status = "A", binary = true, hunks = {} } }
    local tab = open_with(w, {})
    eq(1, #w.notes)
    truthy(w.notes[1].msg:find("/repo/img/a.png", 1, true), w.notes[1].msg)
    truthy(not has_line(w.view.panels[tab], "Files"), vim.inspect(texts(w.view.panels[tab])))
  end)

  it("content that cannot be hashed as the review opens fails the files with why, once", function()
    local w = branch_world()
    local e = { kind = "local_failed", op = "hash_object", detail = "disk full" }
    w.git.hash_object = function(_, cb)
      cb(err(e))
    end
    local tab = open_with(w, {})
    eq({ { msg = result.describe(e), level = vim.log.levels.ERROR } }, w.notes)
    truthy(not has_line(w.view.panels[tab], "Files"), vim.inspect(texts(w.view.panels[tab])))
    eq(0, #w.view.shown)
  end)

  it("an emptied file is the empty file: the same blob from disk, from its loaded buffer and after an edit", function()
    local EMPTY = vim.fn.sha256("")
    for name, buffers in pairs({ disk = {}, buffer = { ["src/a.lua"] = { "" } } }) do
      local w = branch_world()
      w.objects.diffs[SPAN] = {
        { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 3, new_start = 0, new_count = 0, old_lines = { "one", "two", "three" }, new_lines = {} } } },
      }
      eq(EMPTY, marked(w, open_with(w, buffers), "src/a.lua"), name)
    end
    local w = branch_world()
    local tab = open_with(w, {})
    w.branch_answer = ok({ diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} }, changes = {} })
    local bufnr = worktree_buf(w)
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    eq(EMPTY, marked(w, tab, "src/a.lua"), "edited")
    eq({}, last_shown(w).file.lines, "the pane's version is the empty file too")
  end)

  it("a tracked file changed only in a buffer whose merge-base read fails is not dropped: the failure is said, and when git cannot say either whether the file is there, that one's", function()
    local timeout = { kind = "local_failed", op = "show", detail = "timed out after 10 s" }
    local unsaid = { kind = "local_failed", op = "diff", detail = "the repository is locked" }
    for name, case in pairs({
      ["the merge base has it"] = { answer = ok({ { path = "src/c.lua", status = "A", binary = false, hunks = {} } }), said = timeout },
      ["git cannot say"] = { answer = err(unsaid), said = unsaid },
    }) do
      local w = branch_world()
      local show, diff = w.objects.answers.show, w.objects.answers.diff
      w.objects.answers.show = function(rev, path)
        return path == "src/c.lua" and err(timeout) or show(rev, path)
      end
      w.objects.answers.diff = function(base, head, paths)
        if head == MB then
          eq({ "src/c.lua" }, paths)
          return case.answer
        end
        return diff(base, head, paths)
      end
      local tab = open_with(w, { ["src/c.lua"] = { "edited" } })
      eq({ { msg = result.describe(case.said), level = vim.log.levels.ERROR } }, w.notes, name)
      truthy(not has_line(w.view.panels[tab], "Files"), name)
    end
  end)

  it("asks git what the merge base has only when a read of it failed", function()
    local w = branch_world()
    w.objects.files[MB]["src/c.lua"] = { "c1" }
    open_with(w, { ["src/c.lua"] = { "C1" } })
    eq(1, #w.objects.named("diff"), "the ordinary open reads the span's diff alone")
  end)

  it("in a commit's view a mark is at the content I have now, edits made there included", function()
    local w = branch_world()
    w.objects.logs[MB .. ".." .. LOCAL] = w.objects.logs[MB .. ".." .. HEAD]
    local tab = open_with(w, {})
    local bufnr = worktree_buf(w)
    w.review:dispatch(tab, "open", { tab = tab, buf_kind = "panel", line = 1, action = { kind = "commit", sha = C2 } })
    eq(vim.fn.sha256("one\nTWO\nthree\n"), marked(w, tab, "src/a.lua"))
    w.branch_answer = ok({ diff = { path = "src/a.lua", status = "M", binary = false, hunks = {} }, changes = {} })
    w.view.snapshots[bufnr] = { bufnr = bufnr, path = "src/a.lua", lines = { "one", "more" }, changedtick = 7 }
    w.review:buf_changed(bufnr)
    truthy(has_line(w.view.panels[tab], "• M src/a.lua"), vim.inspect(texts(w.view.panels[tab])))
    eq(vim.fn.sha256("one\nmore\n"), marked(w, tab, "src/a.lua"))
  end)
end)
