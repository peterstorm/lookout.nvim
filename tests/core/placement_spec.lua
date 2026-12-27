-- core/placement: the one rule deciding where a stored draft or note stands on the loaded content (FR-010,
-- FR-053, FR-064, FR-107, AD-3, AD-6). Pure, over core/drift: an anchor's lines same → anchored, moved →
-- drifted, changed or gone → outdated; through an item drift (head, drift, unreadable) for every line draft
-- and line note, and through the working tree's content for a branch review's notes.

local COMMIT, HEAD = ("a"):rep(40), ("b"):rep(40)
local PATH = "src/auth.lua"
local FILE = { "local M = {}", "local secure = true", "local v = 1", "", "return M", "-- end", "-- tail" }

local function R(first, last)
  return { first = first, last = last }
end

local function placement()
  return require("lookout.core.placement")
end

local raises_precondition = require("core.support.contract").raises_precondition

describe("stands_on", function()
  it("anchored or drifted at exactly the lines asked about; an outdated item stands on none", function()
    local p = placement()
    for _, kind in ipairs({ "anchored", "drifted" }) do
      local at = { kind = kind, range = R(3, 4) }
      eq({ true, false, false, false }, { p.stands_on(at, R(3, 4)), p.stands_on(at, R(3, 3)), p.stands_on(at, R(4, 4)), p.stands_on(at, R(2, 5)) }, kind)
    end
    for _, cause in ipairs({ "changed", "unreadable" }) do
      eq(false, p.stands_on({ kind = "outdated", cause = cause }, R(3, 4)), cause)
    end
  end)
end)

-- Items ---------------------------------------------------------------------------------------------------

---A draft on `range` of `lines`, written at COMMIT: a `line` or `range` comment, or a suggestion.
local function draft_on(id, lines, range, opts)
  opts = opts or {}
  local d = {
    kind = opts.suggestion and "suggestion" or range.first == range.last and "line" or "range",
    id = id,
    path = PATH,
    side = opts.side or "RIGHT",
    commit = opts.commit or COMMIT,
    snapshot = vim.list_slice(lines, range.first, range.last),
    body = "about " .. id,
  }
  if d.kind == "line" then
    d.line = range.first
  else
    d.range = range
  end
  if d.kind == "suggestion" then
    d.replacement = { "proposed" }
  end
  return d
end

local function file_draft(id)
  return { kind = "file", id = id, path = PATH, side = "RIGHT", commit = COMMIT, body = "whole file" }
end

---A lines note on `range` of `lines`, on the working tree unless `rev` says a commit.
local function note_on(id, lines, range, rev, path)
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

local AT_COMMIT = { kind = "commit", sha = COMMIT }

local function file_note(id, rev)
  return { kind = "file", id = id, path = PATH, rev = rev or { kind = "worktree" }, body = "split this module?" }
end

---The ItemDrift of an item written on the loaded content, of a drift, and of a drift that could not be read.
local AT_HEAD, UNREADABLE = { kind = "head" }, { kind = "unreadable" }
local function through(d)
  return { kind = "drift", drift = d }
end

local CHANGED = { kind = "outdated", cause = "changed" }
local UNREAD = { kind = "outdated", cause = "unreadable" }

-- Generators ----------------------------------------------------------------------------------------------

---Random lines over a small alphabet (repeats are common, so the diff has real choices to make) and
---random edits of them: support.gen.
local gen = require("support.gen")

---@return { old: string[], new: string[], range: lookout.LineRange }
local function random_case(rand)
  local old = gen.random_lines(rand, { min = 1, max = 14, alphabet = gen.ALPHABETS.words })
  local first = rand(1, #old)
  return { old = old, new = gen.random_edit(rand, old, { rewrite = "rewritten " }), range = R(first, rand(first, math.min(#old, first + 4))) }
end

-- Anchors -------------------------------------------------------------------------------------------------

describe("capture", function()
  it("holds the range and the code on it", function()
    eq({ range = R(2, 3), snapshot = { "b", "c" } }, placement().capture({ "a", "b", "c", "d" }, R(2, 3)))
    eq({ range = R(1, 1), snapshot = { "a" } }, placement().capture({ "a" }, R(1, 1)))
  end)

  it("copies what it is given: later changes to the lines or the range leave the anchor alone", function()
    local lines, range = { "a", "b", "c" }, R(1, 2)
    local a = placement().capture(lines, range)
    lines[1], range.last = "changed", 3
    eq({ range = R(1, 2), snapshot = { "a", "b" } }, a)
  end)

  it("raises for a range outside the lines", function()
    local capture, lines = placement().capture, { "a", "b", "c" }
    raises_precondition("capture", capture, lines, R(0, 1))
    raises_precondition("capture", capture, lines, R(3, 4))
    raises_precondition("capture", capture, lines, R(3, 2))
    raises_precondition("capture", capture, {}, R(1, 1))
  end)
end)

describe("relocate", function()
  local old = { "a", "b", "c", "d" }

  ---Where the anchor on b, c stands once `old` became `new`.
  local function relocated(new)
    local p = placement()
    return p.relocate(p.capture(old, R(2, 3)), require("lookout.core.drift").compute(old, new))
  end

  it("an untouched anchor in place stays anchored", function()
    local p = placement()
    eq({ kind = "anchored", range = R(2, 3) }, p.relocate(p.capture(old, R(2, 3)), require("lookout.core.drift").identity(4)))
    eq({ kind = "anchored", range = R(2, 3) }, relocated({ "a", "b", "c", "x", "d" }))
  end)

  it("AS-007: an anchor whose lines moved, unchanged, drifts onto the new lines", function()
    eq({ kind = "drifted", range = R(4, 5) }, relocated({ "x", "y", "a", "b", "c", "d" }))
    eq({ kind = "drifted", range = R(1, 2) }, relocated({ "b", "c", "d" }))
  end)

  it("AS-007: an anchor with an edited, deleted or split line is outdated, as its code changed", function()
    eq(CHANGED, relocated({ "a", "B", "c", "d" }), "edited")
    eq(CHANGED, relocated({ "a", "c", "d" }), "one line deleted")
    eq(CHANGED, relocated({ "a", "d" }), "every line deleted")
    eq(CHANGED, relocated({ "a", "b", "x", "c", "d" }), "split")
  end)

  it("raises for an anchor past the drift's old side", function()
    local p, drift = placement(), require("lookout.core.drift")
    local a = p.capture({ "a", "b", "c" }, R(2, 3))
    eq({ kind = "anchored", range = R(2, 3) }, p.relocate(a, drift.identity(3)))
    raises_precondition("relocate", p.relocate, a, drift.identity(2))
  end)

  it("AS-007: property: a placed anchor finds its snapshot on the new lines, agrees with drift.translate_range, and the identity drift never moves it", function()
    local p, drift = placement(), require("lookout.core.drift")
    local seen = {}
    property(random_case, function(c)
      local a, d = p.capture(c.old, c.range), drift.compute(c.old, c.new)
      eq({ kind = "anchored", range = c.range }, p.relocate(a, drift.identity(#c.old)))
      local got, t = p.relocate(a, d), drift.translate_range(d, c.range)
      seen[got.kind] = true
      if t.kind == "same" or t.kind == "moved" then
        eq({ kind = t.kind == "same" and "anchored" or "drifted", range = t.range }, got)
        eq(a.snapshot, vim.list_slice(c.new, got.range.first, got.range.last), vim.inspect(got))
        eq(got.kind == "anchored", vim.deep_equal(got.range, c.range), "anchored iff in place: " .. vim.inspect(got))
      else
        eq(CHANGED, got)
      end
    end)
    eq({ anchored = true, drifted = true, outdated = true }, seen)
  end)
end)

describe("relocation", function()
  it("written on the loaded content, an anchor stands on its own lines, in a range of its own", function()
    local p = placement()
    local a = p.capture(FILE, R(2, 4))
    local got = p.relocation(a, AT_HEAD)
    eq({ kind = "anchored", range = R(2, 4) }, got)
    got.range.last = 9
    eq(R(2, 4), a.range, "the anchor keeps its range")
  end)

  it("AS-008: an anchor whose drift could not be read is outdated for that cause, never at its stored lines", function()
    local p = placement()
    eq(UNREAD, p.relocation(p.capture(FILE, R(2, 4)), UNREADABLE))
  end)

  it("FR-053: an anchor past the drift's old side is outdated: the file its numbers count lacks its lines", function()
    local p, drift = placement(), require("lookout.core.drift")
    local a = p.capture(FILE, R(6, 7))
    eq(CHANGED, p.relocation(a, through(drift.identity(3))))
    eq(CHANGED, p.relocation(a, through(drift.identity(6))), "one line past is past")
    eq({ kind = "anchored", range = R(6, 7) }, p.relocation(a, through(drift.identity(7))))
  end)

  it("raises without an ItemDrift, or with one outside the closed set, whichever line item asks", function()
    local p = placement()
    local a, d, n = p.capture(FILE, R(2, 2)), draft_on("d", FILE, R(2, 2)), note_on("n", FILE, R(2, 2), AT_COMMIT)
    for _, at in ipairs({ false, { kind = "readable" } }) do
      raises_precondition("ItemDrift", p.relocation, a, at or nil)
      raises_precondition("ItemDrift", p.place_line_draft, d, at or nil)
      raises_precondition("ItemDrift", p.place_line_note, n, at or nil)
    end
  end)

  it("FR-053: property: whatever the item drift, an anchor is placed only on lines that hold its snapshot, and an unreadable one never", function()
    local p, drift = placement(), require("lookout.core.drift")
    property(function(rand)
      local c = random_case(rand)
      c.roll, c.cut = rand(1, 3), rand(0, #c.old)
      return c
    end, function(c)
      -- head: the loaded file is the one written on; drift: maybe one whose old side is cut short
      local at, loaded = AT_HEAD, c.old
      if c.roll == 2 then
        at, loaded = UNREADABLE, c.new
      elseif c.roll == 3 then
        at, loaded = through(drift.compute(vim.list_slice(c.old, 1, c.cut), c.new)), c.new
      end
      local a = p.capture(c.old, c.range)
      local got = p.relocation(a, at)
      if at == UNREADABLE then
        eq(UNREAD, got)
      elseif got.kind == "outdated" then
        eq("changed", got.cause)
      else
        eq(a.snapshot, vim.list_slice(loaded, got.range.first, got.range.last), vim.inspect(c))
      end
    end)
  end)
end)

-- Drafts and notes ----------------------------------------------------------------------------------------

describe("line drafts and line notes", function()
  it("AS-006: property: a line draft and a line note with the same anchor and item drift get the same placement, their anchor's", function()
    local p, drift = placement(), require("lookout.core.drift")
    local seen = {}
    property(function(rand)
      local c = random_case(rand)
      c.at = ({ "head", "unreadable", "drift", "drift", "cut" })[rand(1, 5)]
      c.cut, c.suggestion = rand(0, #c.old), rand(1, 2) == 1
      return c
    end, function(c)
      local old = c.at == "cut" and vim.list_slice(c.old, 1, c.cut) or c.old
      local at = c.at == "head" and AT_HEAD or c.at == "unreadable" and UNREADABLE or through(drift.compute(old, c.new))
      local d = draft_on("d", c.old, c.range, { suggestion = c.suggestion })
      local n = note_on("n", c.old, c.range, AT_COMMIT)
      local want = p.relocation(p.capture(c.old, c.range), at)
      eq({ kind = "lines", draft = d, relocation = want }, p.place_line_draft(d, at))
      eq({ kind = "lines", note = n, relocation = want }, p.place_line_note(n, at))
      seen[want.cause or want.kind] = true
    end)
    eq({ anchored = true, drifted = true, changed = true, unreadable = true }, seen)
  end)

  it("FR-053: written on the loaded content, each kind of line item is anchored on its own lines", function()
    local p = placement()
    for _, r in ipairs({ R(2, 2), R(2, 4) }) do
      for _, d in ipairs({ draft_on("c", FILE, r), draft_on("s", FILE, r, { suggestion = true }) }) do
        eq({ kind = "lines", draft = d, relocation = { kind = "anchored", range = r } }, p.place_line_draft(d, AT_HEAD))
      end
      local n = note_on("n", FILE, r, AT_COMMIT)
      eq({ kind = "lines", note = n, relocation = { kind = "anchored", range = r } }, p.place_line_note(n, AT_HEAD))
    end
  end)

  it("AS-007: a line item follows its moved lines and is outdated once one is rewritten or deleted", function()
    local p, drift = placement(), require("lookout.core.drift")
    local rewritten = vim.deepcopy(FILE)
    rewritten[3] = "local v = 2"
    local range, note = draft_on("r", FILE, R(2, 3)), note_on("n", FILE, R(2, 3), AT_COMMIT)
    for _, case in ipairs({
      { new = FILE, want = { kind = "anchored", range = R(2, 3) } },
      { new = { "-- header", "-- more", unpack(FILE) }, want = { kind = "drifted", range = R(4, 5) } },
      { new = rewritten, want = CHANGED },
      { new = { FILE[1], FILE[4], FILE[5] }, want = CHANGED },
    }) do
      local at = through(drift.compute(FILE, case.new))
      eq(case.want, p.place_line_draft(range, at).relocation, vim.inspect(case.new))
      eq(case.want, p.place_line_note(note, at).relocation, vim.inspect(case.new))
    end
  end)

  it("AS-008: a line draft or note whose item drift could not be read is outdated; a file draft in the same review is unaffected", function()
    local p = placement()
    local n = note_on("n", FILE, R(2, 3), AT_COMMIT)
    local items = {
      draft_on("l", FILE, R(2, 2)),
      draft_on("r", FILE, R(2, 4), { side = "LEFT" }),
      draft_on("s", FILE, R(3, 4), { suggestion = true }),
    }
    for _, d in ipairs(items) do
      eq({ kind = "lines", draft = d, relocation = UNREAD }, p.place_line_draft(d, UNREADABLE), d.id)
    end
    eq({ kind = "lines", note = n, relocation = UNREAD }, p.place_line_note(n, UNREADABLE))
    local f = file_draft("f")
    local placed = p.place_drafts({ items[1], f }, function()
      return UNREADABLE
    end)
    eq({ { kind = "lines", draft = items[1], relocation = UNREAD }, { kind = "file", draft = f } }, placed)
  end)
end)

describe("place_line_note", function()
  it("raises for a working-tree note, whatever the item drift: it has no commit for a drift to run from", function()
    local p = placement()
    local note = note_on("n", FILE, R(2, 3))
    for _, at in ipairs({ AT_HEAD, UNREADABLE, through(require("lookout.core.drift").identity(#FILE)) }) do
      raises_precondition("place_line_note needs a note written at a commit", p.place_line_note, note, at)
    end
  end)
end)

describe("file drafts and file notes", function()
  it("stand on their file, taking no item drift (FR-053)", function()
    local p = placement()
    local d, n, commit_note = file_draft("f"), file_note("n"), file_note("c", AT_COMMIT)
    eq({ kind = "file", draft = d }, p.place_file_draft(d))
    eq({ kind = "file", note = n }, p.place_file_note(n))
    eq({ kind = "file", note = commit_note }, p.place_file_note(commit_note))
  end)
end)

describe("place_drafts", function()
  it("places each line draft through the ItemDrift of its own side, commit and path, in order (FR-053)", function()
    local p, drift = placement(), require("lookout.core.drift")
    local base = { "old 1", "old 2", "old 3" }
    local other, lost = ("c"):rep(40), ("e"):rep(40)
    local right = draft_on("right", FILE, R(2, 2))
    local left = draft_on("left", base, R(2, 2), { side = "LEFT", commit = other })
    local f = file_draft("file")
    local sugg = draft_on("sugg", FILE, R(1, 1), { suggestion = true, commit = HEAD })
    local gone = draft_on("gone", FILE, R(3, 3), { commit = lost })
    local asked = {}
    local placed = p.place_drafts({ right, left, f, sugg, gone }, function(side, commit, path)
      asked[#asked + 1] = { side, commit, path }
      if side == "LEFT" then
        return through(drift.compute(base, { "new 0", "old 1", "old 2", "old 3" }))
      elseif commit == COMMIT then
        return through(drift.compute(FILE, { "x", unpack(FILE) }))
      end
      return commit == HEAD and AT_HEAD or UNREADABLE
    end)
    eq({ { "RIGHT", COMMIT, PATH }, { "LEFT", other, PATH }, { "RIGHT", HEAD, PATH }, { "RIGHT", lost, PATH } }, asked, "a file draft asks for no drift")
    eq({
      { kind = "lines", draft = right, relocation = { kind = "drifted", range = R(3, 3) } },
      { kind = "lines", draft = left, relocation = { kind = "drifted", range = R(3, 3) } },
      { kind = "file", draft = f },
      { kind = "lines", draft = sugg, relocation = { kind = "anchored", range = R(1, 1) } },
      { kind = "lines", draft = gone, relocation = UNREAD },
    }, placed)
  end)

  it("places nothing for no drafts", function()
    eq({}, placement().place_drafts({}, function()
      error("no drift is asked for")
    end))
  end)
end)

-- Working-tree notes --------------------------------------------------------------------------------------

---`local t<i> = <i>` for i in 1..10, with `overrides[i]` in place of line i.
local function numbered(overrides)
  local lines = {}
  for i = 1, 10 do
    lines[i] = (overrides or {})[i] or ("local t%d = %d"):format(i, i)
  end
  return lines
end

---`lines` under the given new first lines.
local function under(above, lines)
  return vim.list_extend(vim.list_slice(above), lines)
end

---`changes` applied to `doc` (an empty branch document without one), stamped.
local function applied(changes, doc)
  local review_doc = require("lookout.core.review_doc")
  local ids = {}
  for i = 1, #changes do
    ids[i] = "rev" .. i
  end
  local empty = review_doc.empty({ kind = "branch", name = "feature/notes", hash8 = "0123abcd" })
  return review_doc.apply(doc or empty, changes, { now = 1, rev_ids = ids })
end

local function doc_of(notes)
  return applied(vim.tbl_map(function(n)
    return { kind = "put_note", note = n }
  end, notes))
end

---The put_note that moves `n` to `range`.
local function moved_to(n, range)
  return { kind = "put_note", note = vim.tbl_extend("force", n, { range = range }) }
end

describe("place_worktree_note", function()
  local base = numbered()
  local note = note_on("n8", base, R(8, 8))

  it("AS-009: a working-tree note stands anchored where the tab first saw it and is moved (drifted) once elsewhere", function()
    local place = placement().place_worktree_note
    eq({ kind = "lines", note = note, relocation = { kind = "anchored", range = R(8, 8) } }, place(note, base, R(8, 8)))
    local moved = moved_to(note, R(10, 10)).note
    eq({ kind = "lines", note = moved, relocation = { kind = "drifted", range = R(10, 10) } }, place(moved, under({ "-- one", "-- two" }, base), R(8, 8)))
  end)

  it("AS-009: a working-tree note whose code is not at its range is outdated, as its code changed", function()
    local place = placement().place_worktree_note
    local want = { kind = "lines", note = note, relocation = CHANGED }
    eq(want, place(note, under({ "-- one", "-- two" }, base), R(8, 8)), "its code left line 8")
    eq(want, place(note, numbered({ [8] = "local t8 = nil" }), R(8, 8)), "rewritten")
    eq(want, place(note, { "short" }, R(8, 8)), "past the end")
  end)

  it("FR-064: a note on a file the tab has no content of stands at its range", function()
    local place = placement().place_worktree_note
    eq({ kind = "lines", note = note, relocation = { kind = "anchored", range = R(8, 8) } }, place(note, nil, R(8, 8)))
    eq({ kind = "lines", note = note, relocation = { kind = "drifted", range = R(8, 8) } }, place(note, nil, R(3, 3)))
  end)

  it("raises for a note written at a commit, whether or not the tab has its file's content", function()
    local place, at_commit = placement().place_worktree_note, note_on("n8", base, R(8, 8), AT_COMMIT)
    raises_precondition("place_worktree_note needs a note on the working tree", place, at_commit, base, R(8, 8))
    raises_precondition("place_worktree_note needs a note on the working tree", place, at_commit, nil, R(8, 8))
  end)

  it("raises without the range the note was first placed at", function()
    raises_precondition("place_worktree_note", placement().place_worktree_note, note, base, nil)
  end)
end)

describe("worktree_relocations", function()
  local base = numbered()

  local function relocations(notes, seen, now)
    return placement().worktree_relocations(doc_of(notes), PATH, seen, now)
  end

  it("AS-009: a note on lines an edit moved follows them: put at its new range with its code and text", function()
    local note = note_on("n8", base, R(8, 8))
    eq({}, relocations({ note }, base, base), "its code is where it was")
    eq({ moved_to(note, R(10, 10)) }, relocations({ note }, base, under({ "-- one", "-- two" }, base)))
  end)

  it("AS-009: a note whose lines were rewritten gets no change, so it keeps its range and original code", function()
    eq({}, relocations({ note_on("n3", base, R(3, 3)) }, base, numbered({ [3] = "local t3 = nil -- rewritten" })))
  end)

  it("FR-107: with nothing seen of the file yet, each note is found again by its own code, in id order", function()
    local note, rewritten, held = note_on("n8", base, R(8, 8)), note_on("n3", base, R(3, 3)), note_on("n1", base, R(1, 1))
    local now = under({ "-- header" }, numbered({ [3] = "local t3 = nil" }))
    eq({ moved_to(held, R(2, 2)), moved_to(note, R(9, 9)) }, relocations({ note, rewritten, held }, nil, now), "the rewritten one stays")
    eq({}, relocations({ held }, nil, base), "a note on its own code stays")
  end)

  it("a note on a repeated line follows the edit from the content seen, not the first copy of its code", function()
    local before = { "if a then", "end", "if b then", "end" }
    local note = note_on("end2", before, R(4, 4))
    eq({ moved_to(note, R(5, 5)) }, relocations({ note }, before, under({ "-- header" }, before)))
  end)

  it("AS-009: a note whose line was cut and pasted elsewhere follows it, though the drift from the content seen says it was deleted", function()
    local p, drift = placement(), require("lookout.core.drift")
    local before, now = { "a1", "a2", "b", "c", "d" }, { "a2", "b", "c", "d", "a1" }
    local note = note_on("cut", before, R(1, 1))
    eq(CHANGED, p.relocate(p.capture(before, R(1, 1)), drift.compute(before, now)), "the drift alone loses it")
    eq({ moved_to(note, R(5, 5)) }, relocations({ note }, before, now))
  end)

  it("a note moved earlier but not yet applied is still found: the answer depends on the document it is given", function()
    local note = note_on("n8", base, R(8, 8))
    local one = under({ "-- one" }, base) -- answered n8 at 9; Review never applied it
    eq({ moved_to(note, R(10, 10)) }, relocations({ note }, one, under({ "-- two" }, one)))
  end)

  it("moves only live worktree lines notes of the path, in id order, and no viewed mark", function()
    local z, a = note_on("z", base, R(2, 2)), note_on("a", base, R(5, 6))
    local doc = applied({
      { kind = "put_note", note = z },
      { kind = "put_note", note = a },
      { kind = "put_note", note = file_note("f") },
      { kind = "put_note", note = note_on("commit", base, R(4, 4), AT_COMMIT) },
      { kind = "put_note", note = note_on("other", base, R(4, 4), nil, "src/other.lua") },
      { kind = "put_note", note = note_on("gone", base, R(4, 4)) },
      { kind = "delete_note", id = "gone" },
      { kind = "put_viewed", viewed = { path = PATH, blob = COMMIT } },
    })
    local now, want = under({ "-- header" }, base), { moved_to(a, R(6, 7)), moved_to(z, R(3, 3)) }
    eq(want, placement().worktree_relocations(doc, PATH, base, now))
    eq(want, placement().worktree_relocations(doc, PATH, nil, now), "nothing seen of the file")
  end)

  ---Notes on random content and two edits of it, the first content seen or not (`fresh`).
  local function random_edits(rand)
    local before = gen.random_lines(rand, { min = 1, max = 12, alphabet = gen.ALPHABETS.branch })
    local notes = {}
    for i = 1, rand(1, 4) do
      local first = rand(1, #before)
      notes[i] = note_on("n" .. i, before, R(first, math.min(#before, first + rand(0, 2))))
    end
    local function edit(lines)
      return gen.random_edit(rand, lines, { numbered_inserts = true, non_empty = true })
    end
    local edits = { edit(before) }
    edits[2] = edit(edits[1])
    return { before = before, notes = notes, edits = edits, fresh = rand(1, 2) == 1 }
  end

  it("AS-009: property: every note it moves holds its own code at its new range, where place_worktree_note stands it; only its range changes", function()
    local p = placement()
    property(random_edits, function(c)
      local doc, seen, first = doc_of(c.notes), nil, {}
      if not c.fresh then
        seen = c.before
      end
      for _, n in ipairs(c.notes) do
        first[n.id] = n.range
      end
      for _, now in ipairs(c.edits) do
        local changes = p.worktree_relocations(doc, PATH, seen, now)
        for _, ch in ipairs(changes) do
          eq("put_note", ch.kind)
          eq(ch.note.snapshot, vim.list_slice(now, ch.note.range.first, ch.note.range.last), "moved onto its own code")
          local stored = doc.notes[ch.note.id].value
          eq(vim.tbl_extend("force", stored, { range = ch.note.range }), ch.note, "only the range changes")
          truthy(not vim.deep_equal(stored.range, ch.note.range), "a put moves the note")
        end
        doc, seen = applied(changes, doc), now
        for id, item in pairs(doc.notes) do
          local n = item.value
          local r = p.place_worktree_note(n, now, first[id]).relocation
          if vim.deep_equal(n.snapshot, vim.list_slice(now, n.range.first, n.range.last)) then
            eq({ kind = vim.deep_equal(n.range, first[id]) and "anchored" or "drifted", range = n.range }, r, "moved iff it left the range first seen")
          else
            eq(CHANGED, r, "never stood on other code")
          end
        end
      end
    end)
  end)

  it("property: applying its answer settles the notes: the same content again changes nothing", function()
    local p = placement()
    property(random_edits, function(c)
      local doc, seen = doc_of(c.notes), nil
      for _, now in ipairs({ c.before, c.edits[1], c.edits[2] }) do
        doc = applied(p.worktree_relocations(doc, PATH, seen, now), doc)
        eq({}, p.worktree_relocations(doc, PATH, now, now), "idempotent over unchanged content")
        seen = now
      end
    end)
  end)

  it("property: a note on unchanged content never moves", function()
    property(random_edits, function(c)
      eq({}, relocations(c.notes, nil, c.before), "first sight")
      eq({}, relocations(c.notes, c.before, vim.deepcopy(c.before)), "unchanged")
    end)
  end)

  it("property: found by its code in unrelated content, a note stands on that code or is outdated where it was", function()
    local p = placement()
    local function random_code(rand, max)
      return gen.random_lines(rand, { min = 1, max = max, alphabet = { "a", "b", "end", "x = 1" } })
    end
    property(function(rand)
      local before = random_code(rand, 10)
      local first = rand(1, #before)
      return { note = note_on("n", before, R(first, math.min(#before, first + rand(0, 2)))), now = random_code(rand, 12) }
    end, function(c)
      local changes = relocations({ c.note }, nil, c.now)
      local stored = #changes > 0 and changes[1].note or c.note
      local r = p.place_worktree_note(stored, c.now, c.note.range).relocation
      if r.kind == "outdated" then
        eq(0, #changes, "a note worktree_relocations moved stands")
      else
        eq(c.note.snapshot, vim.list_slice(c.now, r.range.first, r.range.last), "stands on its own code")
        eq(r.kind == "drifted", not vim.deep_equal(r.range, c.note.range), "drifted iff it left the range first placed")
      end
    end)
  end)
end)
