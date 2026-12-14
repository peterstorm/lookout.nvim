-- core/notes: local notes on targets without a PR (FR-058, FR-064, FR-107). Pure: a note's placement
-- computed through drift (AD-6; never stored), and every note as markdown with `path:line` and the code
-- it was written on (AS-058, AS-068).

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

---Lines over a small alphabet, so repeats are common and the diff has real choices to make.
local function random_lines(rand, max_len)
  local lines = {}
  for i = 1, rand(1, max_len) do
    lines[i] = ({ "a", "b", "end", "", "}" })[rand(1, 5)]
  end
  return lines
end

---A random edit of lines: kept, rewritten, deleted, with lines inserted between them.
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
      out[#out + 1] = "inserted"
    end
  end
  return out
end

---The DraftDrift of a note written on the content loaded, of a drift, and of a drift that could not be read.
local AT_HEAD, UNREADABLE = { kind = "head" }, { kind = "unreadable" }
local function through(d)
  return { kind = "drift", drift = d }
end

describe("place", function()
  it("a file note is placed on its file, whatever `at` says", function()
    local notes = require("lookout.core.notes")
    local drift = require("lookout.core.drift")
    local n = file_note("f1", "src/util.lua", "split this module?")
    for _, at in ipairs({ AT_HEAD, UNREADABLE, through(drift.compute({ "a" }, { "b" })) }) do
      eq({ kind = "file", note = n }, notes.place(n, at), vim.inspect(at))
    end
  end)

  it("a lines note written on the content loaded stays anchored on its range", function()
    local notes = require("lookout.core.notes")
    local n = lines_note("n1", "src/util.lua", R(2, 3), { "b", "c" }, "why?")
    eq({ kind = "lines", note = n, relocation = { kind = "anchored", range = R(2, 3) } }, notes.place(n, AT_HEAD))
  end)

  it("FR-107: a lines note whose drift could not be read is outdated, never placed at its stored range", function()
    local notes = require("lookout.core.notes")
    local n = lines_note("n1", "src/util.lua", R(2, 3), { "b", "c" }, "why?")
    eq({ kind = "lines", note = n, relocation = { kind = "outdated" } }, notes.place(n, UNREADABLE))
  end)

  it("FR-107: a lines note whose range lies past the drift's old side is outdated", function()
    local notes = require("lookout.core.notes")
    local drift = require("lookout.core.drift")
    local n = lines_note("n1", "src/util.lua", R(4, 5), { "d", "e" }, "why?")
    eq({ kind = "outdated" }, notes.place(n, through(drift.identity(4))).relocation)
    eq({ kind = "anchored", range = R(4, 5) }, notes.place(n, through(drift.identity(5))).relocation)
  end)

  it("raises for a lines note placed without a DraftDrift", function()
    local notes = require("lookout.core.notes")
    local n = lines_note("n1", "src/util.lua", R(2, 3), { "b", "c" }, "why?")
    local ok, e = pcall(notes.place, n, nil)
    eq(false, ok)
    truthy(tostring(e):find("place", 1, true) and not tostring(e):find("attempt to", 1, true), tostring(e))
  end)

  it("a lines note follows moved lines, and goes outdated when one of its lines is rewritten or gone", function()
    local notes = require("lookout.core.notes")
    local drift = require("lookout.core.drift")
    local old = { "local t1", "local t2", "local t3", "local t4" }
    local n = lines_note("n1", "src/util.lua", R(2, 3), { "local t2", "local t3" }, "why?")
    eq({ kind = "drifted", range = R(4, 5) }, notes.place(n, through(drift.compute(old, { "x", "y", "local t1", "local t2", "local t3", "local t4" }))).relocation)
    eq({ kind = "anchored", range = R(2, 3) }, notes.place(n, through(drift.compute(old, { "local t1", "local t2", "local t3", "x" }))).relocation)
    eq({ kind = "outdated" }, notes.place(n, through(drift.compute(old, { "local t1", "local T2", "local t3", "local t4" }))).relocation, "rewritten")
    eq({ kind = "outdated" }, notes.place(n, through(drift.compute(old, { "local t1", "local t4" }))).relocation, "gone")
  end)

  it("places a lines note exactly where its anchor relocates, through drift", function()
    local notes = require("lookout.core.notes")
    local anchor = require("lookout.core.anchor")
    local drift = require("lookout.core.drift")
    local seen = {}
    property(function(rand)
      local old = random_lines(rand, 14)
      local first = rand(1, #old)
      return { old = old, new = random_edit(rand, old), range = R(first, rand(first, math.min(#old, first + 4))) }
    end, function(c)
      local a = anchor.capture(c.old, c.range)
      local n = lines_note("n", "f.lua", a.range, a.snapshot, "body")
      local d = drift.compute(c.old, c.new)
      local placed = notes.place(n, through(d))
      eq("lines", placed.kind)
      eq(n, placed.note)
      eq(anchor.relocate(a, d), placed.relocation)
      seen[placed.relocation.kind] = true
    end)
    eq({ anchored = true, drifted = true, outdated = true }, seen)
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
