-- orchestrator/review_reads: what a review tab reads of its target. The interdiff (FR-063, AS-065, AS-066), a commit's
-- view, a file's lines and an edit, over the fake ObjectStore; the interdiff once more over the real git adapter and
-- ObjectStore in a temp repository. A branch review's files as they are now (AS-069), which need loaded buffers, are in
-- review_worktree_spec, their rule in tests/core/review_spec.

local W = require("orchestrator.support.review_world")
local flows = require("orchestrator.support.flows")
local need = require("lookout.core.object_need")

local ok, err, key, HEAD, MB, C1, C2 = W.ok, W.err, W.key, W.HEAD, W.MB, W.C1, W.C2
local PR = W.pr_target().pr

local FAILED = { kind = "local_failed", op = "diff", detail = "bad object" }

---The reads over `objects`, and over whatever of the other ports `ports` gives.
local function reads_over(objects, ports)
  return require("lookout.orchestrator.review_reads").new(vim.tbl_extend("force", { objects = objects, branch = {}, git = {}, lockfiles = { "yarn.lock" } }, ports or {}))
end

---What the read `name` of a world's target answers, with what it asked for in `w.objects`.
local function answer(w, name, ...)
  local args = { ... }
  return flows.answer(function()
    return reads_over(w.objects, { git = w.git })[name](unpack(args))
  end)
end

local ENTRY = { path = "src/a.lua", status = "M", blob = W.BLOB_A, additions = 1, deletions = 1, generated = false, threads = 0 }

describe("review_reads.target", function()
  it("reads a PR's files from its merge base, a lockfile generated, and its commits oldest first", function()
    local w = W.world()
    local span = answer(w, "span", W.pr_target())
    eq(ok({ kind = "commits", need = need.pr(142), base = MB, head = HEAD }), span)
    local whole = answer(w, "target", W.pr_target(), span.value).value
    eq(span.value, whole.span)
    eq({ ["src/a.lua"] = false, ["src/b.lua"] = false, ["yarn.lock"] = true }, vim.iter(whole.files):fold({}, function(all, f)
      all[f.path] = f.generated
      return all
    end))
    eq({ C1, C2 }, vim.tbl_map(function(c)
      return c.sha
    end, whole.commits))
  end)

  it("a commit's log is not read, and a read that fails is the answer", function()
    local w = W.world()
    local target = { kind = "commit", sha = C2, parents = { C1 }, message = "second" }
    local span = answer(w, "span", target)
    eq({}, answer(w, "target", target, span.value).value.commits)
    eq(0, #w.objects.named("log"))
    w.objects.diff_files_error = FAILED
    eq(err(FAILED), answer(w, "target", target, span.value))
  end)
end)

describe("review_reads.commit", function()
  it("is the commit's own diff from its parent, each file with the blob the target has now", function()
    local w = W.world()
    local whole = answer(w, "target", W.pr_target(), answer(w, "span", W.pr_target()).value).value
    local got = answer(w, "commit", whole, C2, PR).value
    eq({ C1, C2 }, { got.own.span.base, got.own.span.head })
    whole.files[1].blob = W.sha(0xa9) -- edited while the commit was read
    eq({ { "src/a.lua", W.sha(0xa9) } }, vim.tbl_map(function(f)
      return { f.path, f.blob }
    end, got.files(whole)))
  end)
end)

describe("review_reads.since", function()
  local THERE = { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "a" }, new_lines = { "b" } } } }

  it("reads the reviewed head against the loaded one on the PR's files, with no context, through the PR's need", function()
    local w = W.world()
    w.objects.diffs[key(C1, HEAD)] = { THERE }
    local got = answer(w, "since", PR, C1, { "src/a.lua", "src/b.lua" }).value
    eq({ need.pr_oids(142, { C1 }).value }, w.objects.needs, "a refetch restores the PR and the reviewed head")
    eq({ { name = "diff", args = { C1, HEAD, { "src/a.lua", "src/b.lua" }, 0 } } }, w.objects.calls)
    eq({ ["src/a.lua"] = THERE }, got.own.diffs)
    eq({ "src/a.lua" }, vim.tbl_map(function(f)
      return f.path
    end, got.files({ files = { ENTRY, vim.tbl_extend("force", ENTRY, { path = "src/b.lua" }) } })))
  end)

  it("with no PR files reads nothing: an empty pathspec would diff the whole tree", function()
    local w = W.world()
    w.objects.diffs[key(C1, HEAD)] = { THERE }
    eq({}, answer(w, "since", PR, C1, {}).value.own.diffs)
    eq({ {}, {} }, { w.objects.calls, w.objects.needs })
  end)

  it("answers a failed read, or a reviewed head that names no object, as its error", function()
    local w = W.world()
    W.fail_since(w, FAILED)
    eq(err(FAILED), answer(w, "since", PR, C1, { "src/a.lua" }))
    eq(false, answer(w, "since", PR, "not-a-sha", { "src/a.lua" }).ok)
  end)
end)

describe("review_reads.lines", function()
  local SPAN = { kind = "commits", need = need.pr(142), base = MB, head = HEAD }
  local function none() end

  it("reads each side where the file is: nothing for the side that lacks it, a renamed file's base at its old path", function()
    local w = W.world()
    w.objects.files[MB]["src/was.lua"] = { "was" }
    for status, case in pairs({
      M = { "src/a.lua", { "one", "two", "three" }, { "one", "TWO", "three" } },
      A = { "src/b.lua", {}, { "b1", "b2" } },
      D = { "yarn.lock", { "v1" }, {} },
      R = { "src/b.lua", { "was" }, { "b1", "b2" }, "src/was.lua" },
    }) do
      eq(ok({ base = case[2], head = case[3] }), answer(w, "lines", SPAN, { path = case[1], status = status, old_path = case[4] }, none), status)
    end
  end)

  it("a working tree's head is the content the tab has once the base is read, an edit made meanwhile included", function()
    local w = W.world()
    local span = { kind = "worktree", need = need.oids({ MB }).value, base = MB, root = "/repo" }
    local now = { "before" }
    local show = w.objects.answers.show
    w.objects.answers.show = function(...)
      now = { "edited" }
      return show(...)
    end
    local got = answer(w, "lines", span, ENTRY, function()
      return now
    end)
    eq(ok({ base = { "one", "two", "three" }, head = { "edited" } }), got)
  end)
end)

describe("review_reads.edit", function()
  local TARGET = W.branch_world().branch_target
  local function whole(diff)
    return { files = { vim.tbl_extend("force", ENTRY, { old_path = "src/was.lua" }) }, diffs = { ["src/a.lua"] = diff }, contents = { ["src/a.lua"] = { "one" } } }
  end
  local SNAP = { path = "src/a.lua", lines = { "one", "two" } }

  ---The answer, with the BranchReview answering `branch`.
  local function edit(w, diff, branch)
    local asked = {}
    local function on_change(_, _, e, _, cb)
      asked[#asked + 1] = e
      cb(branch)
    end
    local reads = reads_over(w.objects, { git = w.git, branch = { on_change = on_change }, read_file = w.ports.read_file })
    return flows.answer(function()
      return reads.edit(TARGET, whole(diff), SNAP, {})
    end), asked
  end

  local DIFF = { path = "src/a.lua", status = "M", binary = false, hunks = { { old_start = 1, old_count = 0, new_start = 2, new_count = 1, old_lines = {}, new_lines = { "two" } } } }

  it("asks BranchReview from the content the tab had, at the file's path in the merge base, and hashes what it is now", function()
    local w = W.world()
    local got, asked = edit(w, DIFF, ok({ diff = DIFF, changes = { "moved" } }))
    eq({ { path = "src/a.lua", base_path = "src/was.lua", was = { "one" }, now = { "one", "two" } } }, asked)
    eq(ok({
      edit = { path = "src/a.lua", diff = DIFF, content = { "one", "two" }, entry = { additions = 1, deletions = 0, blob = vim.fn.sha256("one\ntwo\n") } },
      changes = { "moved" },
    }), got)
  end)

  it("a binary file is its bytes on disk: no diff is asked for", function()
    local w = W.world()
    w.disk["/repo/src/a.lua"] = "\1\2"
    local binary = { path = "src/a.lua", status = "M", binary = true, hunks = {} }
    local got, asked = edit(w, binary, nil)
    eq({ {}, {} }, { asked, got.value.changes })
    eq({ vim.fn.sha256("\1\2"), binary, { "one" } }, { got.value.edit.entry.blob, got.value.edit.diff, got.value.edit.content })
  end)

  it("either read failing is the answer", function()
    local w = W.world()
    eq(err(FAILED), (edit(w, DIFF, err(FAILED))))
    w.git.hash_object = function(_, cb)
      cb(err(FAILED))
    end
    eq(err(FAILED), (edit(w, DIFF, ok({ diff = DIFF, changes = {} }))))
  end)
end)

describe("review_reads.since in a temp repository", function()
  local world = require("support.world")
  local repo = require("support.repo")

  it("shows a file renamed or added since the last look whole, as added, by its PR path", function()
    local r = repo.new()
    local token = "local token = {}\nreturn token\n"
    local reviewed = r:commit({ ["src/token.lua"] = token, ["src/util.lua"] = "local u = 1\n" }, "reviewed")
    local head = r:commit({ ["src/token.lua"] = false, ["src/moved.lua"] = token, ["src/new.lua"] = "x\n", ["src/util.lua"] = "local u = 2\n" }, "rename, add, edit")
    r:snapshot()
    local git = require("lookout.shell.git").new(r.dir, { fetch_ms = 10000, git_ms = 10000 }, function() end, function() end)
    local objects = require("lookout.orchestrator.object_store").new(require("orchestrator.support.object_store").facts("/unused"), {
      git = git,
      shared = require("lookout.shell.ports").repo_share(),
      background = function() end,
      log = function() end,
    })
    local got ---@type table?
    require("lookout.async").view(function()
      return true
    end, function()
      got = reads_over(objects).since({ number = 142, head_oid = head }, reviewed, { "src/moved.lua", "src/new.lua", "src/util.lua" })
    end, require("lookout.async").surface)
    await(function()
      return got ~= nil
    end, world.WAIT_MS * 4, "the interdiff")
    eq(true, got.ok, vim.inspect(got))
    local by_path = got.value.own.diffs
    eq({ "src/moved.lua", "src/new.lua", "src/util.lua" }, vim.fn.sort(vim.tbl_keys(by_path)))
    eq("A", by_path["src/moved.lua"].status, "the old path is outside the pathspec: the rename reads as an addition")
    eq({ "local token = {}", "return token" }, by_path["src/moved.lua"].hunks[1].new_lines, "the whole renamed file")
    eq("A", by_path["src/new.lua"].status)
    eq({ "x" }, by_path["src/new.lua"].hunks[1].new_lines)
    eq("M", by_path["src/util.lua"].status)
    eq({ { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "local u = 1" }, new_lines = { "local u = 2" } } }, by_path["src/util.lua"].hunks, "no context lines")
  end)
end)
