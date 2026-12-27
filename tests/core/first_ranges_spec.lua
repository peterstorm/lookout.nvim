-- core/first_ranges: the range each working-tree lines note had when the tab first saw it (FR-064,
-- FR-025). Set if absent, never overwritten; pure, so every law runs on plain documents.

local first_ranges = require("lookout.core.first_ranges")
local review_doc = require("lookout.core.review_doc")
local fx = require("core.support.review_doc")

---A lines note on the working tree, on first..last of src/a.lua.
local function worktree_note(id, first, last)
  local n = fx.lines_note(id, nil, first, last)
  n.rev = { kind = "worktree" }
  return n
end

---The document holding `notes` and `drafts`, the notes named in `gone` deleted again.
local function doc_of(notes, drafts, gone)
  local puts = {}
  for _, n in ipairs(notes) do
    puts[#puts + 1] = { kind = "put_note", note = n }
  end
  for _, d in ipairs(drafts or {}) do
    puts[#puts + 1] = { kind = "put_draft", draft = d }
  end
  local doc = review_doc.apply(review_doc.empty(fx.KEY), puts, { now = 1, rev_ids = fx.fresh_revs("r", #puts) })
  local deletes = vim.tbl_map(function(id)
    return { kind = "delete_note", id = id }
  end, gone or {})
  return review_doc.apply(doc, deletes, { now = 2, rev_ids = fx.fresh_revs("r", #deletes) })
end

local IDS = { "n1", "n2", "n3" }

---Documents in the order one tab saw them: each note absent, deleted, on the working tree or at a commit,
---at a range of its own.
local function gen_docs(rand)
  local docs = {}
  for i = 1, rand(1, 6) do
    local notes, gone = {}, {}
    for _, id in ipairs(IDS) do
      local fate, first = rand(1, 6), rand(1, 9)
      if fate <= 3 then
        notes[#notes + 1] = worktree_note(id, first, first + rand(0, 2))
      elseif fate == 4 then
        notes[#notes + 1] = fx.lines_note(id, nil, first, first)
      elseif fate == 5 then
        notes[#notes + 1] = worktree_note(id, first, first)
        gone[#gone + 1] = id
      end
    end
    docs[i] = doc_of(notes, { fx.line_draft("n1", nil, rand(1, 9)) }, gone)
  end
  return docs
end

---A range no note has: `of` answers it only when no entry was recorded for the id.
local UNSEEN = { first = 900, last = 901 }

local function recorded(first, id)
  return first_ranges.of(first, worktree_note(id, UNSEEN.first, UNSEEN.last))
end

describe("first_ranges", function()
  it("keeps the range a note was first seen at when the note is seen elsewhere later", function()
    local first = first_ranges.capture(first_ranges.EMPTY, doc_of({ worktree_note("n1", 3, 4) }))
    local moved = worktree_note("n1", 8, 9)
    eq({ first = 3, last = 4 }, first_ranges.of(first, moved))
    eq({ first = 3, last = 4 }, first_ranges.of(first_ranges.capture(first, doc_of({ moved })), moved))
  end)

  it("answers a note no capture saw its own range", function()
    eq({ first = 8, last = 9 }, first_ranges.of(first_ranges.EMPTY, worktree_note("n1", 8, 9)))
  end)

  it("records only live working-tree lines notes: no commit note, file note, draft or deleted note", function()
    local first = first_ranges.capture(first_ranges.EMPTY, doc_of(
      { fx.lines_note("at_commit"), fx.file_note("file"), worktree_note("gone", 1, 2), worktree_note("live", 1, 2) },
      { fx.line_draft("draft"), fx.range_draft("range") },
      { "gone" }
    ))
    eq({ first = 1, last = 2 }, recorded(first, "live"))
    for _, id in ipairs({ "at_commit", "file", "gone", "draft", "range" }) do
      eq(UNSEEN, recorded(first, id), id)
    end
  end)

  it("property: after any captures, a note's entry is its range in the first document it was live in", function()
    property(gen_docs, function(docs)
      local first, expected = first_ranges.EMPTY, {}
      for _, doc in ipairs(docs) do
        first = first_ranges.capture(first, doc)
        for id, item in pairs(doc.notes) do
          local n = item.value
          if n and n.rev.kind == "worktree" and not expected[id] then
            expected[id] = n.range
          end
        end
        for _, id in ipairs(IDS) do
          eq(expected[id] or UNSEEN, recorded(first, id), id)
        end
      end
    end)
  end)

  it("property: a capture changes neither the value nor the document it was given, and EMPTY stays empty", function()
    property(gen_docs, function(docs)
      local first = first_ranges.EMPTY
      for _, doc in ipairs(docs) do
        local first_before, doc_before = vim.deepcopy(first), vim.deepcopy(doc)
        local after = first_ranges.capture(first, doc)
        eq(first_before, first)
        eq(doc_before, doc)
        first = after
      end
      for _, id in ipairs(IDS) do
        eq(UNSEEN, recorded(first_ranges.EMPTY, id))
      end
    end)
  end)
end)
