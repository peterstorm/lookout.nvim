-- core/notes: local notes on targets without a PR (FR-058, FR-064, FR-107). Pure: every note as
-- markdown with `path:line` and the code it was written on (AS-058, AS-068). Where a note stands is
-- core/placement's (placement_spec).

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
