-- core/notes: local notes on targets without a PR (FR-058, FR-064, FR-107). Pure: starting and resuming one,
-- the draft it is composed as, the notes brought to the commit reviewed, and every note as markdown with
-- `path:line` and the code it was written on (AS-058, AS-068). Where a note stands is core/placement's
-- (placement_spec).

local SHA = ("a"):rep(40)

local function R(first, last)
  return { first = first, last = last }
end

local function lines_note(id, path, range, snapshot, body)
  return { kind = "lines", id = id, path = path, rev = { kind = "commit", sha = SHA }, range = range, snapshot = snapshot, body = body }
end

local function file_note(id, path, body)
  return { kind = "file", id = id, path = path, rev = { kind = "worktree" }, body = body }
end

local WORKTREE = { kind = "worktree" }
local HEAD = ("b"):rep(40)

local function anchored(first, last)
  return { kind = "anchored", range = R(first, last) }
end

local function drifted(first, last)
  return { kind = "drifted", range = R(first, last) }
end

---`n` standing at `relocation`; a file note has none.
local function placed(n, relocation)
  return { kind = n.kind, note = n, relocation = relocation }
end

local function on_lines(kind, first, last, path)
  return { kind = kind, path = path or "a.lua", side = "RIGHT", range = R(first, last) }
end

describe("start", function()
  it("a note on lines takes their range and code from the file; S makes a lines note too", function()
    local notes = require("lookout.core.notes")
    for _, kind in ipairs({ "comment", "suggestion" }) do
      eq(
        { kind = "lines", id = "n1", path = "a.lua", rev = WORKTREE, range = R(2, 3), snapshot = { "two", "three" }, body = "" },
        notes.start("n1", on_lines(kind, 2, 3), WORKTREE, { "one", "two", "three", "four" }),
        kind
      )
    end
  end)

  it("C makes a note on the whole file, which needs none of its lines", function()
    eq({ kind = "file", id = "n1", path = "a.lua", rev = WORKTREE, body = "" }, require("lookout.core.notes").start("n1", { kind = "file", path = "a.lua" }, WORKTREE, {}))
  end)
end)

describe("resume", function()
  local n = lines_note("n1", "a.lua", R(3, 3), { "three" }, "why?")
  local f = file_note("f1", "a.lua", "split it")

  it("a lines note is resumed on exactly the lines it stands on, as stored, never at the numbers it was written with", function()
    local notes = require("lookout.core.notes")
    eq(n, notes.resume({ placed(f), placed(n, anchored(3, 3)) }, on_lines("comment", 3, 3)))
    local moved = { placed(f), placed(n, drifted(7, 7)) }
    eq(n, notes.resume(moved, on_lines("suggestion", 7, 7)))
    eq(nil, notes.resume(moved, on_lines("comment", 3, 3)))
    eq(nil, notes.resume(moved, on_lines("comment", 7, 8)))
    eq(nil, notes.resume(moved, on_lines("comment", 7, 7, "b.lua")))
  end)

  it("an outdated note is resumed by no request on lines", function()
    local notes = require("lookout.core.notes")
    for _, cause in ipairs({ "changed", "unreadable" }) do
      eq(nil, notes.resume({ placed(n, { kind = "outdated", cause = cause }) }, on_lines("comment", 3, 3)), cause)
    end
  end)

  it("C resumes the path's file note and no lines note", function()
    local notes = require("lookout.core.notes")
    eq(f, notes.resume({ placed(n, anchored(3, 3)), placed(f) }, { kind = "file", path = "a.lua" }))
    eq(nil, notes.resume({ placed(n, anchored(3, 3)) }, { kind = "file", path = "a.lua" }))
    eq(nil, notes.resume({ placed(f) }, { kind = "file", path = "b.lua" }))
  end)
end)

describe("as_draft", function()
  it("shows a note at its place with its code and text, as a line, range or file draft", function()
    local notes = require("lookout.core.notes")
    eq(
      { kind = "line", id = "n1", path = "a.lua", side = "RIGHT", commit = SHA, line = 3, snapshot = { "three" }, body = "why?" },
      notes.as_draft(lines_note("n1", "a.lua", R(3, 3), { "three" }, "why?"))
    )
    eq(
      { kind = "range", id = "n1", path = "a.lua", side = "RIGHT", commit = SHA, range = R(3, 4), snapshot = { "three", "four" }, body = "why?" },
      notes.as_draft(lines_note("n1", "a.lua", R(3, 4), { "three", "four" }, "why?"))
    )
    eq({ kind = "file", id = "f1", path = "a.lua", side = "RIGHT", commit = "", body = "split it" }, notes.as_draft(file_note("f1", "a.lua", "split it")))
  end)
end)

describe("follow", function()
  it("a note whose lines moved is copied and stored at its new lines on the commit reviewed, its code and text kept", function()
    local n = lines_note("n1", "a.lua", R(3, 3), { "three" }, "why?")
    local now = vim.tbl_extend("force", n, { range = R(7, 7), rev = { kind = "commit", sha = HEAD } })
    eq({ notes = { now }, changes = { { kind = "put_note", note = now } }, unread = 0 }, require("lookout.core.notes").follow({ n }, { placed(n, drifted(7, 7)) }, HEAD))
    eq(R(3, 3), n.range, "the note given is left alone")
  end)

  it("every other note is copied as stored and stores nothing; those whose drift could not be read are counted", function()
    local list = {
      lines_note("a", "a.lua", R(1, 1), { "one" }, ""),
      lines_note("b", "a.lua", R(2, 2), { "two" }, ""),
      lines_note("c", "a.lua", R(3, 3), { "three" }, ""),
      file_note("f", "a.lua", ""),
      lines_note("new", "a.lua", R(4, 4), { "four" }, "added since the placements were read"),
    }
    eq(
      { notes = list, changes = {}, unread = 1 },
      require("lookout.core.notes").follow(list, {
        placed(list[1], anchored(1, 1)),
        placed(list[2], { kind = "outdated", cause = "changed" }),
        placed(list[3], { kind = "outdated", cause = "unreadable" }),
        placed(list[4]),
      }, HEAD)
    )
  end)

  it("a note edited since it was placed moves with the text it has now; one deleted since does not come back", function()
    local n, gone = lines_note("n1", "a.lua", R(3, 3), { "three" }, "old"), lines_note("n2", "a.lua", R(4, 4), { "four" }, "")
    local got = require("lookout.core.notes").follow(
      { vim.tbl_extend("force", n, { body = "new" }) },
      { placed(n, drifted(7, 7)), placed(gone, drifted(8, 8)) },
      HEAD
    )
    eq({ 1, 1, "new" }, { #got.notes, #got.changes, got.changes[1].note.body })
  end)

  it("a working-tree note is never moved to a commit", function()
    local n = vim.tbl_extend("force", lines_note("n1", "a.lua", R(3, 3), { "three" }, ""), { rev = WORKTREE })
    eq({ notes = { n }, changes = {}, unread = 0 }, require("lookout.core.notes").follow({ n }, { placed(n, drifted(7, 7)) }, HEAD))
  end)
end)

describe("markdown", function()
  it("no notes copy as nothing", function()
    eq("", require("lookout.core.notes").markdown({}))
  end)

  it("a note on one line copies as path:line, its code fenced, then its text", function()
    local notes = require("lookout.core.notes")
    local n = lines_note("n1", "src/notes.lua", R(3, 3), { "local n3 = 3" }, "rename n3?")
    eq("src/notes.lua:3\n```\nlocal n3 = 3\n```\nrename n3?", notes.markdown({ n }))
  end)

  it("a note on several lines names the range, and a file note its path", function()
    local notes = require("lookout.core.notes")
    eq(
      "src/old.lua:4-5\n```\nlocal o4 = 4\nlocal o5 = 5\n```\nwhy both?",
      notes.markdown({ lines_note("n1", "src/old.lua", R(4, 5), { "local o4 = 4", "local o5 = 5" }, "why both?") })
    )
    eq("src/old.lua\nremove this module?", notes.markdown({ file_note("f1", "src/old.lua", "remove this module?") }))
  end)

  it("quotes the code a note was written on, so an outdated note quotes its original code", function()
    local notes = require("lookout.core.notes")
    local outdated = lines_note("n1", "src/util.lua", R(3, 3), { "local t3 = 3" }, "note on t3")
    local copied = notes.markdown({ outdated })
    truthy(copied:find("src/util.lua:3", 1, true), copied)
    truthy(copied:find("local t3 = 3", 1, true), copied)
  end)

  it("copies every note, by path, a file note before line notes, then by line and id, a blank line apart", function()
    local notes = require("lookout.core.notes")
    local copied = notes.markdown({
      lines_note("b", "src/util.lua", R(8, 8), { "local t8 = 8" }, "second at 8"),
      lines_note("z", "src/old.lua", R(9, 9), { "local o9 = 9" }, "at 9"),
      lines_note("a", "src/util.lua", R(8, 8), { "local t8 = 8" }, "first at 8"),
      file_note("f", "src/util.lua", "whole file"),
      lines_note("y", "src/old.lua", R(4, 4), { "local o4 = 4" }, "at 4"),
    })
    eq(table.concat({
      "src/old.lua:4\n```\nlocal o4 = 4\n```\nat 4",
      "src/old.lua:9\n```\nlocal o9 = 9\n```\nat 9",
      "src/util.lua\nwhole file",
      "src/util.lua:8\n```\nlocal t8 = 8\n```\nfirst at 8",
      "src/util.lua:8\n```\nlocal t8 = 8\n```\nsecond at 8",
    }, "\n\n"), copied)
  end)

  it("a note without text copies as its place and code alone, so the notes stay a blank line apart", function()
    local notes = require("lookout.core.notes")
    eq("src/util.lua:3\n```\nlocal t3 = 3\n```", notes.markdown({ lines_note("n1", "src/util.lua", R(3, 3), { "local t3 = 3" }, "") }))
    eq("src/util.lua", notes.markdown({ file_note("f1", "src/util.lua", "") }))
    eq(
      "src/old.lua\n\nsrc/old.lua:4\n```\nlocal o4 = 4\n```\n\nsrc/util.lua:3\n```\nlocal t3 = 3\n```\nwhy?",
      notes.markdown({
        lines_note("n2", "src/util.lua", R(3, 3), { "local t3 = 3" }, "why?"),
        lines_note("n1", "src/old.lua", R(4, 4), { "local o4 = 4" }, ""),
        file_note("f1", "src/old.lua", ""),
      })
    )
  end)

  it("fences code holding backticks with a longer fence, so the code cannot close it", function()
    local notes = require("lookout.core.notes")
    local n = lines_note("n1", "README.md", R(1, 3), { "```lua", "x()", "```" }, "nested fence")
    eq("README.md:1-3\n````\n```lua\nx()\n```\n````\nnested fence", notes.markdown({ n }))
  end)

  it("leaves the notes it copies alone", function()
    local notes = require("lookout.core.notes")
    local list = { lines_note("b", "b.lua", R(1, 1), { "x" }, "b"), lines_note("a", "a.lua", R(1, 1), { "y" }, "a") }
    local before = vim.deepcopy(list)
    notes.markdown(list)
    eq(before, list)
  end)
end)
