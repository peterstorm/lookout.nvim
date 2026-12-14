-- orchestrator/branch_review (FR-064, AS-069, FR-107, AD-25): a branch review's diff from the merge base
-- to the buffer's lines (unsaved edits included), and its local notes relocated as that content changes,
-- answered as DocChanges for Review to apply. Driven through BranchReview.new over a fake ObjectStore
-- whose reads record every need and call.

local MODULE = "lookout.orchestrator.branch_review"

local MERGE_BASE = ("b"):rep(40)
local OTHER_BASE = ("c"):rep(40)
local HEAD = ("d"):rep(40)
local COMMIT = ("e"):rep(40)
local PATH = "src/util.lua"

local function ok(v)
  return { ok = true, value = v }
end

local function err(e)
  return { ok = false, error = e }
end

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

local function snapshot(lines, path)
  return { bufnr = 7, path = path or PATH, lines = lines, changedtick = 1 }
end

local KEY = { kind = "branch", name = "feature/notes", hash8 = "0123abcd" }

---A worktree note on `lines[range]` of `path`.
local function lines_note(id, lines, range, path, rev)
  return {
    kind = "lines",
    id = id,
    path = path or PATH,
    rev = rev or { kind = "worktree" },
    range = range,
    snapshot = vim.list_slice(lines, range.first, range.last),
    body = "about " .. id,
  }
end

---`changes` applied to `doc` (an empty branch document without one), stamped.
local function applied(changes, doc)
  local review_doc = require("lookout.core.review_doc")
  local ids = {}
  for i = 1, #changes do
    ids[i] = "rev" .. i
  end
  return review_doc.apply(doc or review_doc.empty(KEY), changes, { now = 1, rev_ids = ids })
end

local function doc_of(notes)
  return applied(vim.tbl_map(function(n)
    return { kind = "put_note", note = n }
  end, notes))
end

---A fake ObjectStore over in-memory commits: `files[sha][path]` are a commit's file lines; `added[path]`
---marks a path the working tree added since the merge base (what `git diff <merge base> -- <path>`
---reports as "A"). `answers.show` overrides show's answer; `hold` keeps show answers until `release`.
local function fake_objects(opts)
  opts = opts or {}
  local o = {
    files = opts.files or { [MERGE_BASE] = { [PATH] = numbered("t", 10) } },
    added = opts.added or {},
    answers = opts.answers or {},
    needs = {}, ---@type lookout.ObjectNeed[]
    calls = {}, ---@type { name: string, args: any[] }[]
    held = {}, ---@type fun()[]
    hold = opts.hold,
  }

  function o.release()
    local held = o.held
    o.held = {}
    for _, answer in ipairs(held) do
      answer()
    end
  end

  function o.named(name)
    return vim.tbl_filter(function(c)
      return c.name == name
    end, o.calls)
  end

  function o:reads(need)
    o.needs[#o.needs + 1] = vim.deepcopy(need)
    return {
      show = function(rev, path, cb)
        o.calls[#o.calls + 1] = { name = "show", args = { rev, path } }
        local function answer()
          if o.answers.show then
            return cb(o.answers.show)
          end
          local lines = o.files[rev] and o.files[rev][path]
          if lines then
            return cb(ok(vim.deepcopy(lines)))
          end
          cb(err({ kind = "local_failed", op = "show", detail = "exit 128: path '" .. path .. "' does not exist" }))
        end
        if o.hold then
          o.held[#o.held + 1] = answer
        else
          answer()
        end
      end,
      diff = function(base, head, paths, context, cb)
        o.calls[#o.calls + 1] = { name = "diff", args = { base, head, vim.deepcopy(paths), context } }
        local diffs = {}
        for _, p in ipairs(paths) do
          if o.added[p] then
            diffs[#diffs + 1] = { path = p, status = "A", binary = false, hunks = {} }
          end
        end
        cb(ok(diffs))
      end,
    }
  end

  return o
end

---Calls on_change and answers what its callback got (the fakes answer synchronously unless held).
local function change(branch, lines, doc, opts)
  opts = opts or {}
  local got
  branch:on_change(opts.target or target(opts.root), snapshot(lines, opts.path), doc or doc_of({}), function(r)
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

  it("answers a deletion with the line it followed, and a buffer equal to the merge base with no hunks", function()
    local branch = require(MODULE).new(fake_objects())
    local now = numbered("t", 10)
    eq({}, changed_value(now, nil, { branch = branch }).diff.hunks, "unchanged")
    table.remove(now, 10)
    table.remove(now, 1)
    eq({
      { old_start = 1, old_count = 1, new_start = 0, new_count = 0, old_lines = { "local t1 = 1" }, new_lines = {} },
      { old_start = 10, old_count = 1, new_start = 8, new_count = 0, old_lines = { "local t10 = 10" }, new_lines = {} },
    }, changed_value(now, nil, { branch = branch }).diff.hunks)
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
      branch:on_change(target(), snapshot(numbered("t", 10, { [i] = "edit" })), doc_of({}), function(r)
        answers[#answers + 1] = { i = i, first = r.value.diff.hunks[1].new_start }
      end)
    end
    eq({}, answers, "nothing before the read answers")
    objects.release()
    eq(1, #objects.named("show"), "one read")
    eq({ { i = 1, first = 1 }, { i = 2, first = 2 }, { i = 3, first = 3 } }, answers)
  end)
end)

describe("note relocation", function()
  local base = numbered("t", 10)

  it("a note on lines an edit moved follows them: put at its new range with its code and text", function()
    local branch = require(MODULE).new(fake_objects())
    local note = lines_note("n8", base, R(8, 8))
    local doc = doc_of({ note })
    eq({}, changed_value(base, doc, { branch = branch }).changes, "its code is where it was")
    local now = vim.list_extend({ "-- one", "-- two" }, vim.deepcopy(base))
    local moved = vim.tbl_extend("force", note, { range = R(10, 10) })
    eq({ { kind = "put_note", note = moved } }, changed_value(now, doc, { branch = branch }).changes)
  end)

  it("a note whose lines were rewritten is outdated: no change, so it keeps its range and original code", function()
    local branch = require(MODULE).new(fake_objects())
    local doc = doc_of({ lines_note("n3", base, R(3, 3)) })
    changed_value(base, doc, { branch = branch })
    local now = numbered("t", 10, { [3] = "local t3 = nil -- rewritten" })
    eq({}, changed_value(now, doc, { branch = branch }).changes)
  end)

  it("with nothing seen of the file yet (a new session), a note is found again by its own code", function()
    local branch = require(MODULE).new(fake_objects())
    local note = lines_note("n8", base, R(8, 8))
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(base))
    eq({ { kind = "put_note", note = vim.tbl_extend("force", note, { range = R(9, 9) }) } },
      changed_value(now, doc_of({ note }), { branch = branch }).changes)
  end)

  it("a note on a repeated line follows the edit, not the first copy of its code", function()
    local branch = require(MODULE).new(fake_objects({ files = { [MERGE_BASE] = { [PATH] = { "a" } } } }))
    local before = { "if a then", "end", "if b then", "end" }
    local note = lines_note("end2", before, R(4, 4))
    local doc = doc_of({ note })
    changed_value(before, doc, { branch = branch })
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(before))
    eq({ { kind = "put_note", note = vim.tbl_extend("force", note, { range = R(5, 5) }) } },
      changed_value(now, doc, { branch = branch }).changes)
  end)

  it("a note moved earlier but not yet applied is still found: the answer depends on the document it is given", function()
    local branch = require(MODULE).new(fake_objects())
    local note = lines_note("n8", base, R(8, 8))
    local doc = doc_of({ note })
    changed_value(base, doc, { branch = branch })
    local one = vim.list_extend({ "-- one" }, vim.deepcopy(base))
    changed_value(one, doc, { branch = branch }) -- answered n8 at 9; Review never applied it
    local two = vim.list_extend({ "-- two" }, vim.deepcopy(one))
    eq({ { kind = "put_note", note = vim.tbl_extend("force", note, { range = R(10, 10) }) } },
      changed_value(two, doc, { branch = branch }).changes)
  end)

  it("moves only live worktree lines notes of this file, in id order", function()
    local branch = require(MODULE).new(fake_objects())
    local file_note = { kind = "file", id = "f", path = PATH, rev = { kind = "worktree" }, body = "file" }
    local doc = applied({
      { kind = "put_note", note = lines_note("z", base, R(2, 2)) },
      { kind = "put_note", note = lines_note("a", base, R(5, 6)) },
      { kind = "put_note", note = file_note },
      { kind = "put_note", note = lines_note("commit", base, R(4, 4), PATH, { kind = "commit", sha = COMMIT }) },
      { kind = "put_note", note = lines_note("other", base, R(4, 4), "src/other.lua") },
      { kind = "put_note", note = lines_note("gone", base, R(4, 4)) },
      { kind = "delete_note", id = "gone" },
    })
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(base))
    eq({
      { kind = "put_note", note = vim.tbl_extend("force", lines_note("a", base, R(5, 6)), { range = R(6, 7) }) },
      { kind = "put_note", note = vim.tbl_extend("force", lines_note("z", base, R(2, 2)), { range = R(3, 3) }) },
    }, changed_value(now, doc, { branch = branch }).changes)
  end)

  it("leaves viewed marks to the blob comparison: an edit writes no viewed change", function()
    local branch = require(MODULE).new(fake_objects())
    local doc = applied({ { kind = "put_viewed", viewed = { path = PATH, blob = COMMIT } } })
    changed_value(base, doc, { branch = branch })
    eq({}, changed_value(numbered("t", 10, { [4] = "edited" }), doc, { branch = branch }).changes)
  end)

  it("remembers content per working tree: another checkout's buffer of the same path is not its old side", function()
    local branch = require(MODULE).new(fake_objects())
    local before = { "if a then", "end", "if b then", "end" }
    local note = lines_note("end2", before, R(4, 4))
    local doc = doc_of({ note })
    changed_value(before, doc, { branch = branch, root = "/elsewhere" })
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(before))
    -- nothing seen under /repo: found by its code, whose first copy is line 3 of the new content
    local moved = changed_value(now, doc, { branch = branch, root = "/repo" }).changes
    eq(1, #moved)
    eq({ "end" }, vim.list_slice(now, moved[1].note.range.first, moved[1].note.range.last))
  end)

  ---Lines over a small alphabet, so repeats are common and the diff has real choices to make.
  local function random_lines(rand, max_len)
    local lines = {}
    for i = 1, rand(1, max_len) do
      lines[i] = ({ "a", "b", "end", "", "}", "x = 1" })[rand(1, 6)]
    end
    return lines
  end

  ---A random edit: lines kept, rewritten or deleted, with lines inserted between them.
  local function random_edit(rand, lines)
    local out = {}
    for _, line in ipairs(lines) do
      local roll = rand(1, 10)
      if roll <= 6 then
        out[#out + 1] = line
      elseif roll <= 8 then
        out[#out + 1] = "local " .. rand(1, 3)
      end
      if rand(1, 6) == 1 then
        out[#out + 1] = "inserted " .. rand(1, 2)
      end
    end
    return #out > 0 and out or { "" }
  end

  local function random_case(rand)
    local before = random_lines(rand, 12)
    local notes = {}
    for i = 1, rand(1, 4) do
      local first = rand(1, #before)
      notes[i] = lines_note("n" .. i, before, R(first, math.min(#before, first + rand(0, 2))))
    end
    local edits = { random_edit(rand, before) }
    edits[2] = random_edit(rand, edits[1])
    return { before = before, notes = notes, edits = edits, fresh = rand(1, 2) == 1 }
  end

  it("property: every note it moves holds its own code at its new range", function()
    property(random_case, function(c)
      local branch = require(MODULE).new(fake_objects())
      local doc = doc_of(c.notes)
      if not c.fresh then
        changed_value(c.before, doc, { branch = branch })
      end
      for _, now in ipairs(c.edits) do
        local changes = changed_value(now, doc, { branch = branch }).changes
        for _, ch in ipairs(changes) do
          eq("put_note", ch.kind)
          eq(ch.note.snapshot, vim.list_slice(now, ch.note.range.first, ch.note.range.last), "moved onto its own code")
          local stored = doc.notes[ch.note.id].value
          eq(vim.tbl_extend("force", stored, { range = ch.note.range }), ch.note, "only the range changes")
          truthy(not vim.deep_equal(stored.range, ch.note.range), "a put moves the note")
        end
        doc = applied(changes, doc)
      end
    end)
  end)

  it("property: applying its answer settles the notes: the same content again changes nothing", function()
    property(random_case, function(c)
      local branch = require(MODULE).new(fake_objects())
      local doc = doc_of(c.notes)
      for _, now in ipairs({ c.before, c.edits[1], c.edits[2] }) do
        doc = applied(changed_value(now, doc, { branch = branch }).changes, doc)
        eq({}, changed_value(now, doc, { branch = branch }).changes, "idempotent over unchanged content")
      end
    end)
  end)

  it("property: a note on unchanged content never moves, and nothing outside its section changes", function()
    property(random_case, function(c)
      local branch = require(MODULE).new(fake_objects())
      local doc = doc_of(c.notes)
      eq({}, changed_value(c.before, doc, { branch = branch }).changes, "first sight")
      eq({}, changed_value(vim.deepcopy(c.before), doc, { branch = branch }).changes, "unchanged")
    end)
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

  it("AS-069: a path the merge base lacks is added, every line in one hunk", function()
    local d = require(MODULE).diff(PATH, nil, { "a", "b" })
    eq("A", d.status)
    eq({ { old_start = 0, old_count = 0, new_start = 1, new_count = 2, old_lines = {}, new_lines = { "a", "b" } } }, d.hunks)
  end)

  it("FR-107: relocations put a note whose code the branch moved since at its new lines, with nothing seen of the file", function()
    local note = lines_note("n8", base, R(8, 8))
    local rewritten = lines_note("n3", base, R(3, 3))
    local held = lines_note("n1", base, R(1, 1))
    local now = vim.list_extend({ "-- header" }, numbered("t", 10, { [3] = "local t3 = nil" }))
    eq({
      { kind = "put_note", note = vim.tbl_extend("force", held, { range = R(2, 2) }) },
      { kind = "put_note", note = vim.tbl_extend("force", note, { range = R(9, 9) }) },
    }, require(MODULE).relocations(doc_of({ note, rewritten, held }), PATH, now), "in id order; the rewritten one stays")
    eq({}, require(MODULE).relocations(doc_of({ held }), PATH, base), "a note on its own code stays")
  end)

  it("FR-107: relocations leave notes of other paths, commit notes and file notes alone", function()
    local now = vim.list_extend({ "-- header" }, vim.deepcopy(base))
    local doc = doc_of({
      lines_note("other", base, R(4, 4), "src/other.lua"),
      lines_note("commit", base, R(4, 4), PATH, { kind = "commit", sha = COMMIT }),
      { kind = "file", id = "f", path = PATH, rev = { kind = "worktree" }, body = "file" },
    })
    eq({}, require(MODULE).relocations(doc, PATH, now))
  end)

  it("FR-064: place answers a note at its range anchored where the tab first placed it, moved (↷) once elsewhere, outdated once its code is not there", function()
    local place = require(MODULE).place
    local note = lines_note("n8", base, R(8, 8))
    eq({ kind = "lines", note = note, relocation = { kind = "anchored", range = R(8, 8) } }, place(note, base, R(8, 8)))
    local now = vim.list_extend({ "-- one", "-- two" }, vim.deepcopy(base))
    local moved = vim.tbl_extend("force", note, { range = R(10, 10) })
    eq({ kind = "lines", note = moved, relocation = { kind = "drifted", range = R(10, 10) } }, place(moved, now, R(8, 8)))
    eq({ kind = "lines", note = note, relocation = { kind = "outdated" } }, place(note, now, R(8, 8)), "its code left line 8")
    local rewritten = numbered("t", 10, { [8] = "local t8 = nil" })
    eq({ kind = "lines", note = note, relocation = { kind = "outdated" } }, place(note, rewritten, R(8, 8)))
    eq({ kind = "lines", note = note, relocation = { kind = "outdated" } }, place(note, { "short" }, R(8, 8)), "past the end")
  end)

  it("FR-064: place answers a note on a file the tab has no content of at its range, and a file note as a file note", function()
    local place = require(MODULE).place
    local note = lines_note("n8", base, R(8, 8))
    eq({ kind = "lines", note = note, relocation = { kind = "anchored", range = R(8, 8) } }, place(note, nil, R(8, 8)))
    local file_note = { kind = "file", id = "f", path = PATH, rev = { kind = "worktree" }, body = "file" }
    eq({ kind = "file", note = file_note }, place(file_note, base, nil))
  end)

  it("property: place never stands a note on lines that are not its code, and after relocations every note whose code is found stands", function()
    ---Exactly `n` lines of code over four symbols (no blank line): not the describe's random_lines.
    local function random_code_lines(rand, n)
      local lines = {}
      for i = 1, n do
        lines[i] = ({ "a", "b", "end", "x = 1" })[rand(1, 4)]
      end
      return lines
    end
    property(function(rand)
      local before = random_code_lines(rand, rand(1, 10))
      local first = rand(1, #before)
      local range = R(first, math.min(#before, first + rand(0, 2)))
      local now = random_code_lines(rand, rand(1, 12))
      return { note = lines_note("n", before, range), now = now }
    end, function(c)
      local M = require(MODULE)
      local doc = doc_of({ c.note })
      local changes = M.relocations(doc, PATH, c.now)
      local stored = #changes > 0 and changes[1].note or c.note
      local placed = M.place(stored, c.now, c.note.range)
      if placed.relocation.kind ~= "outdated" then
        local r = placed.relocation.range
        eq(c.note.snapshot, vim.list_slice(c.now, r.first, r.last), "stands on its own code")
        eq(placed.relocation.kind == "drifted", not vim.deep_equal(r, c.note.range), "↷ iff it left the range first placed")
      else
        eq(0, #changes, "a note relocations moved stands")
      end
    end)
  end)
end)

describe("preconditions", function()
  it("raises for a target that is no branch review, or a buffer that is no file of the repository", function()
    local branch = require(MODULE).new(fake_objects())
    local pr = { kind = "commit", sha = HEAD, subject = "s", message = "s", author = "a" }
    local okk, e = pcall(branch.on_change, branch, pr, snapshot({ "x" }), doc_of({}), function() end)
    eq(false, okk)
    truthy(tostring(e):find("branch review", 1, true), tostring(e))
    okk, e = pcall(branch.on_change, branch, target(), { bufnr = 1, lines = { "x" }, changedtick = 1 }, doc_of({}), function() end)
    eq(false, okk)
    truthy(tostring(e):find("path", 1, true), tostring(e))
  end)
end)
