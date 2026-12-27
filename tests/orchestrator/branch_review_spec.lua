-- orchestrator/branch_review (FR-064, AS-069, FR-107, AD-25): a branch review's diff from the merge base
-- to the buffer's lines (unsaved edits included), and its local notes relocated as that content changes,
-- answered as DocChanges for Review to apply. Driven through BranchReview.new over a fake ObjectStore
-- whose reads record every need and call.

local MODULE = "lookout.orchestrator.branch_review"

local MERGE_BASE = ("b"):rep(40)
local OTHER_BASE = ("c"):rep(40)
local HEAD = ("d"):rep(40)
local PATH = "src/util.lua"

local results = require("support.results")
local ok, err = results.ok, results.err

local function R(first, last)
  return { first = first, last = last }
end

---`local <p><i> = <i>` for i in 1..n, with `overrides[i]` in place of line i.
local function numbered(p, n, overrides)
  local lines = {}
  for i = 1, n do
    lines[i] = (overrides or {})[i] or ("local %s%d = %d"):format(p, i, i)
  end
  return lines
end

local function target(root)
  return {
    kind = "branch",
    head = { kind = "branch", name = "feature/notes", oid = HEAD },
    base_branch = "main",
    merge_base = MERGE_BASE,
    root = root or "/repo",
  }
end

---An edit of `path` to `lines`; `over` replaces fields (`was`, `base_path`).
local function edit(lines, path, over)
  return vim.tbl_extend("force", { path = path or PATH, base_path = path or PATH, now = lines }, over or {})
end

local KEY = { kind = "branch", name = "feature/notes", hash8 = "0123abcd" }

---A worktree note on `lines[range]` of PATH.
local function lines_note(id, lines, range)
  return {
    kind = "lines",
    id = id,
    path = PATH,
    rev = { kind = "worktree" },
    range = range,
    snapshot = vim.list_slice(lines, range.first, range.last),
    body = "about " .. id,
  }
end

---A branch document holding `notes`.
local function doc_of(notes)
  local review_doc = require("lookout.core.review_doc")
  local changes, ids = {}, {}
  for i, n in ipairs(notes) do
    changes[i], ids[i] = { kind = "put_note", note = n }, "rev" .. i
  end
  return review_doc.apply(review_doc.empty(KEY), changes, { now = 1, rev_ids = ids })
end

---A fake ObjectStore over in-memory commits: `files[sha][path]` are a commit's file lines; `added[path]`
---marks a path the working tree added since the merge base (what `git diff <merge base> -- <path>`
---reports as "A"). `answers[name]` overrides a read's answer; `hold` keeps answers until `release`
---(orchestrator.support.object_store).
local function fake_objects(opts)
  opts = opts or {}
  local o = require("orchestrator.support.object_store").new({ answers = opts.answers, hold = opts.hold })
  o.files = opts.files or { [MERGE_BASE] = { [PATH] = numbered("t", 10) } }
  o.added = opts.added or {}
  o.defaults = {
    show = function(rev, path)
      local lines = o.files[rev] and o.files[rev][path]
      if lines then
        return ok(vim.deepcopy(lines))
      end
      return err({ kind = "local_failed", op = "show", detail = "exit 128: path '" .. path .. "' does not exist" })
    end,
    diff = function(_, _, paths)
      local diffs = {}
      for _, p in ipairs(paths) do
        if o.added[p] then
          diffs[#diffs + 1] = { path = p, status = "A", binary = false, hunks = {} }
        end
      end
      return ok(diffs)
    end,
  }
  return o
end
---Calls on_change and answers what its callback got (the fakes answer synchronously unless held).
local function change(branch, lines, doc, opts)
  opts = opts or {}
  local got
  branch:on_change(opts.target or target(opts.root), edit(lines, opts.path, opts.over), doc or doc_of({}), function(r)
    got = r
  end)
  return got
end

local function changed_value(lines, doc, opts)
  local r = change(opts.branch, lines, doc, opts)
  truthy(r and r.ok, "on_change answered: " .. vim.inspect(r))
  return r.value
end

describe("diff", function()
  it("answers the file's diff from the merge base to the buffer's lines, unsaved edits included", function()
    local objects = fake_objects()
    local branch = require(MODULE).new(objects)
    local now = numbered("t", 10, { [2] = 'local t2 = "two"' })
    table.insert(now, 5, "local unsaved = true")
    local v = changed_value(now, nil, { branch = branch })
    eq({
      path = PATH,
      status = "M",
      binary = false,
      hunks = {
        { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "local t2 = 2" }, new_lines = { 'local t2 = "two"' } },
        { old_start = 4, old_count = 0, new_start = 5, new_count = 1, old_lines = {}, new_lines = { "local unsaved = true" } },
      },
    }, v.diff)
    eq({ { kind = "oids", oids = { MERGE_BASE } } }, objects.needs, "the merge base read through objects:reads")
    eq({ { name = "show", args = { MERGE_BASE, PATH } } }, objects.calls, "the merge-base content, nothing else")
  end)

  it("a file absent at the merge base is added: every buffer line in one hunk", function()
    local objects = fake_objects({ added = { ["src/notes.lua"] = true } })
    local branch = require(MODULE).new(objects)
    local now = numbered("n", 3)
    local v = changed_value(now, nil, { branch = branch, path = "src/notes.lua" })
    eq({
      path = "src/notes.lua",
      status = "A",
      binary = false,
      hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 3, old_lines = {}, new_lines = now } },
    }, v.diff)
    eq({ "show", "diff" }, vim.tbl_map(function(c)
      return c.name
    end, objects.calls))
    eq({ MERGE_BASE, nil, { "src/notes.lua" }, 0 }, objects.named("diff")[1].args, "the working tree's diff of that file alone")
  end)

  it("an empty buffer is an empty file: an empty file at the merge base has no hunks, an added one no lines", function()
    local objects = fake_objects({ files = { [MERGE_BASE] = { ["empty.txt"] = {} } }, added = { ["new.txt"] = true } })
    local branch = require(MODULE).new(objects)
    eq({}, changed_value({ "" }, nil, { branch = branch, path = "empty.txt" }).diff.hunks)
    local added = changed_value({ "" }, nil, { branch = branch, path = "new.txt" }).diff
    eq("A", added.status)
    eq({}, added.hunks)
  end)

  it("a merge-base read failure the working tree does not explain is answered as that error", function()
    local objects = fake_objects()
    local branch = require(MODULE).new(objects)
    local r = change(branch, { "x" }, nil, { path = "src/untracked.lua" })
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    eq("show", r.error.op)
  end)

  it("a missing merge-base object is answered as object_missing, with no second read", function()
    local missing = err({ kind = "object_missing", sha = MERGE_BASE })
    local objects = fake_objects({ answers = { show = missing } })
    local branch = require(MODULE).new(objects)
    eq(missing, change(branch, { "x" }, nil, {}))
    eq(1, #objects.calls, "the ObjectStore did the one refetch; no diff after a miss")
  end)

  it("reads a file's merge-base content once: later changes of that file make no git read", function()
    local objects = fake_objects({ files = { [MERGE_BASE] = { [PATH] = numbered("t", 10), ["src/a.lua"] = { "a" } } } })
    local branch = require(MODULE).new(objects)
    for i = 1, 3 do
      changed_value(numbered("t", 10, { [i] = "edit " .. i }), nil, { branch = branch })
    end
    eq(1, #objects.calls, "one read for three changes")
    changed_value({ "b" }, nil, { branch = branch, path = "src/a.lua" })
    eq({ MERGE_BASE, "src/a.lua" }, objects.calls[2].args, "another file is read on its own")
    local moved = vim.tbl_extend("force", target(), { merge_base = OTHER_BASE })
    objects.files[OTHER_BASE] = { [PATH] = { "x" } }
    eq({ { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "x" }, new_lines = { "y" } } },
      changed_value({ "y" }, nil, { branch = branch, target = moved }).diff.hunks, "a new merge base is read again")
  end)

  it("a file renamed since the merge base is diffed from its old path there, under its path now", function()
    local objects = fake_objects({ files = { [MERGE_BASE] = { ["src/old.lua"] = { "one", "two" } } } })
    local branch = require(MODULE).new(objects)
    local diff = changed_value({ "one", "TWO" }, nil, { branch = branch, over = { base_path = "src/old.lua" } }).diff
    eq({ PATH, "M" }, { diff.path, diff.status })
    eq({ { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "two" }, new_lines = { "TWO" } } }, diff.hunks)
  end)

  it("a failed read is not remembered: the next change reads again", function()
    local objects = fake_objects({ answers = { show = err({ kind = "local_failed", op = "show", detail = "timed out after 5000 ms" }) } })
    local branch = require(MODULE).new(objects)
    eq(false, change(branch, { "x" }, nil, {}).ok)
    objects.answers.show = nil
    truthy(change(branch, { "x" }, nil, {}).ok)
    eq(2, #objects.named("show"))
  end)

  it("changes made while the read is out share it and are answered in the order they were made", function()
    local objects = fake_objects({ hold = true })
    local branch = require(MODULE).new(objects)
    local answers = {}
    for i = 1, 3 do
      branch:on_change(target(), edit(numbered("t", 10, { [i] = "edit" })), doc_of({}), function(r)
        answers[#answers + 1] = { i = i, first = r.value.diff.hunks[1].new_start }
      end)
    end
    eq({}, answers, "nothing before the read answers")
    objects.release()
    eq(1, #objects.named("show"), "one read")
    eq({ { i = 1, first = 1 }, { i = 2, first = 2 }, { i = 3, first = 3 } }, answers)
  end)
end)

describe("note relocation (the rule is core/placement's worktree_relocations)", function()
  it("relocates through the content the notes were last placed on: a note on a repeated line follows the edit, not the first copy of its code", function()
    local branch = require(MODULE).new(fake_objects({ files = { [MERGE_BASE] = { [PATH] = { "a" } } } }))
    local before = { "if a then", "end", "if b then", "end" }
    local note = lines_note("end2", before, R(4, 4))
    local doc = doc_of({ note })
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(before))
    eq({ { kind = "put_note", note = vim.tbl_extend("force", note, { range = R(5, 5) }) } },
      changed_value(now, doc, { branch = branch, over = { was = before } }).changes)
  end)

  it("without that content finds a note by its code", function()
    local branch = require(MODULE).new(fake_objects())
    local before = { "if a then", "end", "if b then", "end" }
    local note = lines_note("end2", before, R(4, 4))
    local doc = doc_of({ note })
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(before))
    -- the first copy of its code is line 3 of the new content
    local moved = changed_value(now, doc, { branch = branch }).changes
    eq(1, #moved)
    eq({ "end" }, vim.list_slice(now, moved[1].note.range.first, moved[1].note.range.last))
  end)
end)

describe("the working tree as a review opens it (pure)", function()
  local base = numbered("t", 10)

  it("AS-069: diff answers what on_change answers for the same lines, unsaved edits included", function()
    local M = require(MODULE)
    local now = numbered("t", 10, { [2] = 'local t2 = "two"' })
    table.insert(now, 5, "local unsaved = true")
    local live = changed_value(now, doc_of({}), { branch = M.new(fake_objects()) }).diff
    eq(live, M.diff(PATH, base, now))
    local additions, deletions = 0, 0
    for _, h in ipairs(M.diff(PATH, base, now).hunks) do
      additions, deletions = additions + h.new_count, deletions + h.old_count
    end
    eq({ 2, 1 }, { additions, deletions }, "the committed line and the unsaved one")
  end)

  it("AS-012: diff draws a file with every kind of change as its former hunk-rebuilding loop did: an edit, an insertion, a moved line, deletions inside and at the end", function()
    local base_lines = { "local x = 1", "keep 1", "keep 2", "gone", "keep 3", "p", "q", "keep 4", "tail" }
    local now = { "local x = 2", "keep 1", "inserted", "keep 2", "keep 3", "q", "p", "keep 4" }
    eq({
      path = PATH,
      status = "M",
      binary = false,
      hunks = {
        { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "local x = 1" }, new_lines = { "local x = 2" } },
        { old_start = 2, old_count = 0, new_start = 3, new_count = 1, old_lines = {}, new_lines = { "inserted" } },
        { old_start = 4, old_count = 1, new_start = 4, new_count = 0, old_lines = { "gone" }, new_lines = {} },
        { old_start = 6, old_count = 1, new_start = 5, new_count = 0, old_lines = { "p" }, new_lines = {} },
        { old_start = 7, old_count = 0, new_start = 7, new_count = 1, old_lines = {}, new_lines = { "p" } },
        { old_start = 9, old_count = 1, new_start = 8, new_count = 0, old_lines = { "tail" }, new_lines = {} },
      },
    }, require(MODULE).diff(PATH, base_lines, now))
  end)

  it("AS-069: a path the merge base lacks is added, every line in one hunk", function()
    local d = require(MODULE).diff(PATH, nil, { "a", "b" })
    eq("A", d.status)
    eq({ { old_start = 0, old_count = 0, new_start = 1, new_count = 2, old_lines = {}, new_lines = { "a", "b" } } }, d.hunks)
  end)
end)

describe("preconditions", function()
  it("raises for a target that is no branch review", function()
    local branch = require(MODULE).new(fake_objects())
    local pr = { kind = "commit", sha = HEAD, subject = "s", message = "s", author = "a" }
    local okk, e = pcall(branch.on_change, branch, pr, edit({ "x" }), doc_of({}), function() end)
    eq(false, okk)
    truthy(tostring(e):find("branch review", 1, true), tostring(e))

  end)
end)
