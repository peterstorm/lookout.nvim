-- core/store_merge: the item-level merge a save runs under the review-file lock, the tombstone GC, and
-- the lost-edit notice (AD-4, NFR-023). Documents are built through review_doc.apply, the production
-- write path, so every item here is one a session could have written.

local store_merge = require("lookout.core.store_merge")
local review_doc = require("lookout.core.review_doc")

local fx = require("core.support.review_doc")
local KEY, SHA, SECTIONS, stamp = fx.KEY, fx.SHA, fx.SECTIONS, fx.stamp
local file_draft, line_draft, range_draft, suggestion = fx.file_draft, fx.line_draft, fx.range_draft, fx.suggestion
local file_note, lines_note, viewed, refused, record = fx.file_note, fx.lines_note, fx.viewed, fx.refused, fx.record
local assert_well_formed, fresh_revs = fx.assert_well_formed, fx.fresh_revs
local DAY = 86400
local NOW = 100 * DAY

---`doc` after one apply of `changes` at `now`, change i taking rev `revs[i]`.
local function edit(doc, now, changes, revs)
  return review_doc.apply(doc, changes, { now = now, rev_ids = revs })
end

local function put(d)
  return { kind = "put_draft", draft = d }
end

local function del(id)
  return { kind = "delete_draft", id = id }
end

---A base document holding drafts d1 and d2 (revs "b1", "b2") and a viewed mark on src/a.lua ("bv").
local function base_doc()
  return edit(
    review_doc.empty(KEY),
    10,
    { put(file_draft("d1")), put(file_draft("d2")), { kind = "put_viewed", viewed = viewed("src/a.lua") } },
    { "b1", "b2", "bv" }
  )
end

describe("store_merge.merge", function()
  it("takes theirs for an item only theirs changed", function()
    local base = base_doc()
    local theirs = edit(base, 20, { put(file_draft("d1", "theirs")) }, { "t1" })
    local out = store_merge.merge(base, base, theirs, NOW)
    eq(theirs.drafts.d1, out.doc.drafts.d1)
    eq({}, out.conflicts)
  end)

  it("takes mine for an item only mine changed, its prev_rev naming the stored rev mine saw", function()
    local base = base_doc()
    -- two edits before one save: review_doc's prev_rev names the unsaved middle rev
    local mine = edit(edit(base, 20, { put(file_draft("d1", "one")) }, { "m1" }), 30, { put(file_draft("d1", "two")) }, { "m2" })
    eq("m1", mine.drafts.d1.prev_rev)
    local out = store_merge.merge(base, mine, base, NOW)
    eq({ rev = "m2", prev_rev = "b1", at = 30, deleted = false, value = file_draft("d1", "two") }, out.doc.drafts.d1)
    eq({}, out.conflicts)
  end)

  it("keeps an item neither side changed as it is stored", function()
    local base = base_doc()
    local out = store_merge.merge(base, base, base, NOW)
    eq(base.drafts, out.doc.drafts)
    eq(base.viewed, out.doc.viewed)
  end)

  it("keeps different items changed by each side", function()
    local base = base_doc()
    local mine = edit(base, 20, { put(file_draft("d1", "mine")), put(file_draft("m-new")) }, { "m1", "m2" })
    local theirs = edit(base, 25, { put(file_draft("d2", "theirs")), put(file_draft("t-new")) }, { "t1", "t2" })
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq(file_draft("d1", "mine"), out.doc.drafts.d1.value)
    eq(file_draft("d2", "theirs"), out.doc.drafts.d2.value)
    eq(file_draft("m-new"), out.doc.drafts["m-new"].value)
    eq(file_draft("t-new"), out.doc.drafts["t-new"].value)
    eq({}, out.conflicts)
  end)

  it("lets mine, the later save, win an item both changed, keeps the base rev as prev_rev and reports the conflict", function()
    local base = base_doc()
    local mine = edit(base, 20, { put(file_draft("d1", "mine")) }, { "m1" })
    local theirs = edit(base, 25, { put(file_draft("d1", "theirs")) }, { "t1" })
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq({ rev = "m1", prev_rev = "b1", at = 20, deleted = false, value = file_draft("d1", "mine") }, out.doc.drafts.d1)
    eq({ { section = "drafts", id = "d1" } }, out.conflicts)
  end)

  it("reports no conflict when both sides stored the same content, and records theirs as replaced", function()
    local base = base_doc()
    local mine = edit(base, 20, { { kind = "put_viewed", viewed = viewed("src/b.lua") } }, { "m1" })
    local theirs = edit(base, 25, { { kind = "put_viewed", viewed = viewed("src/b.lua") } }, { "t1" })
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq({ rev = "m1", prev_rev = "t1", at = 20, deleted = false, value = viewed("src/b.lua") }, out.doc.viewed["src/b.lua"])
    eq({}, out.conflicts)
  end)

  it("keeps the stored item when theirs already holds mine's very edit (a retried save)", function()
    local base = base_doc()
    local mine = edit(base, 20, { put(file_draft("d1", "mine")) }, { "m1" })
    local first = store_merge.merge(base, mine, base, NOW)
    local again = store_merge.merge(base, mine, first.doc, NOW)
    eq(first.doc, again.doc)
    eq({}, again.conflicts)
  end)

  it("never deletes by absence: an item mine lacks keeps theirs", function()
    local base = base_doc()
    local theirs = edit(base, 25, { put(file_draft("d1", "theirs")) }, { "t1" })
    local mine = vim.deepcopy(base)
    mine.drafts.d1 = nil
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq(theirs.drafts.d1, out.doc.drafts.d1)
  end)

  it("merges tombstones like edits", function()
    local base = base_doc()
    local mine = edit(base, NOW, { del("d1") }, { "m1" })
    local theirs = edit(base, NOW, { del("d2") }, { "t1" })
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq({ rev = "m1", prev_rev = "b1", at = NOW, deleted = true }, out.doc.drafts.d1)
    eq(theirs.drafts.d2, out.doc.drafts.d2)
    eq({}, out.conflicts)
  end)

  it("lets mine's delete win over theirs' edit, and mine's edit win over theirs' delete", function()
    local base = base_doc()
    local mine = edit(base, NOW, { del("d1"), put(file_draft("d2", "mine")) }, { "m1", "m2" })
    local theirs = edit(base, NOW, { put(file_draft("d1", "theirs")), del("d2") }, { "t1", "t2" })
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq({ rev = "m1", prev_rev = "b1", at = NOW, deleted = true }, out.doc.drafts.d1)
    eq(file_draft("d2", "mine"), out.doc.drafts.d2.value)
    eq({ { section = "drafts", id = "d1" }, { section = "drafts", id = "d2" } }, out.conflicts)
  end)

  it("lets mine's edit stand over a tombstone theirs dropped as expired, without a conflict", function()
    local base = edit(base_doc(), 10, { del("d1") }, { "x1" })
    local theirs = vim.deepcopy(base)
    theirs.drafts.d1 = nil
    local mine = edit(base, NOW, { put(file_draft("d1", "revived")) }, { "m1" })
    local out = store_merge.merge(base, mine, theirs, NOW)
    eq({ rev = "m1", prev_rev = "x1", older_revs = { "b1" }, at = NOW, deleted = false, value = file_draft("d1", "revived") }, out.doc.drafts.d1)
    eq({}, out.conflicts)
  end)

  it("merges every section by its own key, submissions and viewed paths included", function()
    local base = review_doc.empty(KEY)
    local mine = edit(base, 20, {
      { kind = "put_viewed", viewed = viewed("lua/x.lua") },
      { kind = "put_note", note = file_note("n1", "a.lua") },
    }, { "m1", "m2" })
    local theirs = edit(base, 25, {
      { kind = "put_refused", refused = refused("r1") },
      { kind = "put_viewed", viewed = viewed("lua/y.lua") },
    }, { "t1", "t2" })
    theirs = review_doc.claim(theirs, { kind = "new", record = record("s1") }, stamp(26, "t3")).doc
    local out = store_merge.merge(base, mine, theirs, NOW)
    local paths = vim.tbl_keys(out.doc.viewed)
    table.sort(paths)
    eq({ "lua/x.lua", "lua/y.lua" }, paths)
    eq(file_note("n1", "a.lua"), out.doc.notes.n1.value)
    eq(refused("r1"), out.doc.refused.r1.value)
    eq(record("s1"), out.doc.submissions.s1.value)
  end)

  it("keeps the document's schema and key", function()
    local base = base_doc()
    local out = store_merge.merge(base, base, base, NOW)
    eq(1, out.doc.schema)
    eq(KEY, out.doc.key)
  end)

  it("lists conflicts in section order, then by id", function()
    local base = review_doc.empty(KEY)
    local function changes(tag)
      return {
        { kind = "put_note", note = file_note("n1", tag) },
        put(file_draft("z", tag)),
        put(file_draft("a", tag)),
        { kind = "put_viewed", viewed = viewed("p", string.rep(tag == "m" and "1" or "2", 40)) },
      }
    end
    local mine = edit(base, 20, changes("m"), { "m1", "m2", "m3", "m4" })
    local theirs = edit(base, 25, changes("t"), { "t1", "t2", "t3", "t4" })
    eq({
      { section = "drafts", id = "a" },
      { section = "drafts", id = "z" },
      { section = "viewed", id = "p" },
      { section = "notes", id = "n1" },
    }, store_merge.merge(base, mine, theirs, NOW).conflicts)
  end)

  it("reports in `saved` the rev of every item this save stored from mine, per section", function()
    local base = base_doc()
    local mine = edit(base, 20, { put(file_draft("d1", "mine")), { kind = "put_note", note = file_note("n1", "a") } }, { "m1", "m2" })
    local theirs = edit(base, 25, { put(file_draft("d2", "theirs")) }, { "t1" })
    eq(
      { drafts = { d1 = "m1" }, viewed = {}, notes = { n1 = "m2" }, refused = {}, submissions = {} },
      store_merge.merge(base, mine, theirs, NOW).saved
    )
  end)

  it("raises when `now` is missing", function()
    local base = base_doc()
    local ok, e = pcall(store_merge.merge, base, base, base)
    eq(false, ok)
    truthy(tostring(e):find("now", 1, true), e)
  end)
end)

describe("store_merge.merge tombstone GC", function()
  local function doc_with_tombstone_at(at)
    return edit(base_doc(), at, { del("d1") }, { "x1" })
  end

  it("drops a tombstone older than 30 days", function()
    local doc = doc_with_tombstone_at(NOW - 30 * DAY - 1)
    eq(nil, store_merge.merge(doc, doc, doc, NOW).doc.drafts.d1)
  end)

  it("keeps a tombstone exactly 30 days old", function()
    local doc = doc_with_tombstone_at(NOW - 30 * DAY)
    eq(doc.drafts.d1, store_merge.merge(doc, doc, doc, NOW).doc.drafts.d1)
  end)

  it("never drops a live item, however old", function()
    local doc = base_doc() -- written at 10, about 100 days before NOW
    eq(doc.drafts, store_merge.merge(doc, doc, doc, NOW).doc.drafts)
  end)

  it("drops an expired tombstone mine wrote, and leaves it out of `saved`", function()
    local base = base_doc()
    local mine = edit(base, 20, { del("d1") }, { "m1" })
    local out = store_merge.merge(base, mine, base, NOW)
    eq(nil, out.doc.drafts.d1)
    eq({}, out.saved.drafts)
  end)
end)

describe("store_merge.lost", function()
  local function saved(drafts)
    return { drafts = drafts }
  end

  it("names nothing while my rev is the stored one", function()
    eq({}, store_merge.lost(saved({ d1 = "b1" }), base_doc()))
  end)

  it("names nothing when another session edited on top of my write", function()
    local doc = edit(base_doc(), 20, { put(file_draft("d1", "on top")) }, { "t1" })
    eq("b1", doc.drafts.d1.prev_rev)
    eq({}, store_merge.lost(saved({ d1 = "b1" }), doc))
  end)

  ---`doc` after `n` saves of d1 by one other session, each made on what the one before stored.
  local function saves_on_top(doc, n, tag)
    for i = 1, n do
      local mine = edit(doc, 20 + i, { put(file_draft("d1", tag .. i)) }, { tag .. i })
      doc = store_merge.merge(doc, mine, doc, NOW).doc
    end
    return doc
  end

  it("names nothing when another session saved several edits on top of my write, one after another", function()
    eq({}, store_merge.lost(saved({ d1 = "b1" }), saves_on_top(base_doc(), 2, "t")))
    eq({}, store_merge.lost(saved({ d1 = "b1" }), saves_on_top(base_doc(), 33, "t")))
  end)

  it("names an item edited past what older_revs keeps: told too often rather than too little", function()
    eq(1, #store_merge.lost(saved({ d1 = "b1" }), saves_on_top(base_doc(), 34, "t")))
  end)

  it("names an item replaced without seeing my write also after more edits on top of that one", function()
    local base = base_doc()
    local disk = store_merge.merge(base, edit(base, 20, { put(file_draft("d1", "loser")) }, { "l1" }), base, NOW)
    local winner = edit(base, 25, { put(file_draft("d1", "winner")) }, { "w1" })
    local final = saves_on_top(store_merge.merge(base, winner, disk.doc, NOW).doc, 3, "w-on-")
    eq({ { section = "drafts", id = "d1", item = final.drafts.d1 } }, store_merge.lost(disk.saved, final))
  end)

  it("names nothing when a session wrote the same content as another that had seen my write", function()
    local base = base_doc()
    local one = store_merge.merge(base, edit(base, 20, { put(file_draft("d1", "same")) }, { "s1" }), base, NOW).doc
    local two = store_merge.merge(base, edit(base, 21, { put(file_draft("d1", "same")) }, { "s2" }), one, NOW).doc
    eq({ "s2", "s1", "b1" }, review_doc.revs_of(two.drafts.d1))
    eq({}, store_merge.lost(saved({ d1 = "b1" }), two))
  end)

  it("names an item a later save replaced without seeing my write", function()
    local base = base_doc()
    local loser = edit(base, 20, { put(file_draft("d1", "loser")) }, { "l1" })
    local disk = store_merge.merge(base, loser, base, NOW)
    local winner = edit(base, 25, { put(file_draft("d1", "winner")) }, { "w1" })
    local final = store_merge.merge(base, winner, disk.doc, NOW).doc
    eq({ { section = "drafts", id = "d1", item = final.drafts.d1 } }, store_merge.lost(disk.saved, final))
  end)

  it("carries the stored item that replaced mine, whose rev becomes the one to watch", function()
    local doc = edit(base_doc(), 20, { put(file_draft("d1", "theirs")) }, { "t1" })
    local entry = store_merge.lost(saved({ d1 = "m-unseen" }), doc)[1]
    eq({ rev = "t1", prev_rev = "b1", at = 20, deleted = false, value = file_draft("d1", "theirs") }, entry.item)
    eq({}, store_merge.lost(saved({ d1 = entry.item.rev }), doc), "adopting the winner's rev reports it once")
  end)

  it("names an item a later save deleted without seeing my write", function()
    local doc = edit(base_doc(), 20, { del("d1") }, { "t1" })
    eq({ { section = "drafts", id = "d1", item = doc.drafts.d1 } }, store_merge.lost(saved({ d1 = "m-unseen" }), doc))
  end)

  it("names nothing for an item no longer stored (an expired tombstone)", function()
    eq({}, store_merge.lost(saved({ gone = "m1" }), base_doc()))
  end)

  it("lists lost items in section order, then by id, and accepts sections with nothing saved", function()
    local my = { viewed = { ["src/a.lua"] = "m3" }, drafts = { d2 = "m2", d1 = "m1" } }
    local doc = base_doc()
    eq({
      { section = "drafts", id = "d1", item = doc.drafts.d1 },
      { section = "drafts", id = "d2", item = doc.drafts.d2 },
      { section = "viewed", id = "src/a.lua", item = doc.viewed["src/a.lua"] },
    }, store_merge.lost(my, doc))
  end)

  it("raises on a section a review document does not have", function()
    local ok, e = pcall(store_merge.lost, { comments = { x = "r" } }, base_doc())
    eq(false, ok)
    truthy(tostring(e):find("comments", 1, true), e)
  end)
end)

describe("store_merge.describe_lost", function()
  ---The line for the entry `lost` makes when `theirs` replaced this session's unseen write of section[id].
  local function line_for(section, id, theirs)
    local entries = store_merge.lost({ [section] = { [id] = "m-unseen" } }, theirs)
    eq(1, #entries)
    return store_merge.describe_lost(entries[1])
  end

  local function one(change)
    return edit(review_doc.empty(KEY), 5, { change }, { "t1" })
  end

  it("names a line draft by path:line", function()
    eq(
      "lookout: your draft at src/a.lua:12 was replaced by a later save in another session",
      line_for("drafts", "d1", one(put(line_draft("d1", "src/a.lua", 12))))
    )
  end)

  it("names a range draft and a suggestion by path:first-last, a one-line suggestion by path:line", function()
    eq(
      "lookout: your draft at lib/b.lua:3-5 was replaced by a later save in another session",
      line_for("drafts", "d1", one(put(range_draft("d1", "lib/b.lua", 3, 5))))
    )
    eq(
      "lookout: your draft at lib/b.lua:7 was replaced by a later save in another session",
      line_for("drafts", "d1", one(put(suggestion("d1", "lib/b.lua", 7, 7))))
    )
  end)

  it("names a file draft by its path", function()
    eq(
      "lookout: your draft at src/a.lua was replaced by a later save in another session",
      line_for("drafts", "d1", one(put(file_draft("d1"))))
    )
  end)

  it("says deleted, without a place, for a draft a later save deleted", function()
    local doc = edit(one(put(file_draft("d1"))), 6, { del("d1") }, { "t2" })
    eq("lookout: your draft was deleted by a later save in another session", line_for("drafts", "d1", doc))
  end)

  it("names a viewed mark by its path, live or deleted", function()
    local doc = one({ kind = "put_viewed", viewed = viewed("docs/x.md") })
    eq(
      "lookout: your viewed mark on docs/x.md was replaced by a later save in another session",
      line_for("viewed", "docs/x.md", doc)
    )
    doc = edit(doc, 6, { { kind = "delete_viewed", path = "docs/x.md" } }, { "t2" })
    eq(
      "lookout: your viewed mark on docs/x.md was deleted by a later save in another session",
      line_for("viewed", "docs/x.md", doc)
    )
  end)

  it("names notes by path and range", function()
    eq(
      "lookout: your note at a.lua:2-4 was replaced by a later save in another session",
      line_for("notes", "n1", one({ kind = "put_note", note = lines_note("n1", "a.lua", 2, 4) }))
    )
    eq(
      "lookout: your note at a.lua was replaced by a later save in another session",
      line_for("notes", "n1", one({ kind = "put_note", note = file_note("n1", "a.lua") }))
    )
  end)

  it("names a kept reply and a submission record", function()
    eq(
      "lookout: your unsent reply was replaced by a later save in another session",
      line_for("refused", "r1", one({ kind = "put_refused", refused = refused("r1") }))
    )
    local doc = review_doc.claim(review_doc.empty(KEY), { kind = "new", record = record("s1") }, stamp(5, "c1")).doc
    eq(
      "lookout: your review submission was replaced by a later save in another session",
      line_for("submissions", "s1", doc)
    )
  end)

  it("cleans a hostile path into one line without control characters", function()
    local hostile = "src/\27[31mevil\nfile\r\0.lua"
    local got = line_for("drafts", "d1", one(put(line_draft("d1", hostile, 3))))
    eq("lookout: your draft at src/[31mevil file.lua:3 was replaced by a later save in another session", got)
    truthy(not got:find("%c"), "no control character")
  end)

  it("needs nothing but the entry: the document it came from may since have changed", function()
    local doc = one(put(line_draft("d1", "src/a.lua", 12)))
    local entry = store_merge.lost({ drafts = { d1 = "m-unseen" } }, doc)[1]
    doc = edit(doc, 6, { del("d1") }, { "t2" })
    eq("lookout: your draft at src/a.lua:12 was replaced by a later save in another session", store_merge.describe_lost(entry))
  end)

  it("raises on a section a review document does not have", function()
    local tombstone = { rev = "r", at = 1, deleted = true }
    local ok, e = pcall(store_merge.describe_lost, { section = "comments", id = "x", item = tombstone })
    eq(false, ok)
    truthy(tostring(e):find("comments", 1, true), e)
  end)
end)

describe("store_merge.SECTIONS", function()
  it("is the review document's five sections, in the order conflicts and lost entries are listed", function()
    eq({ "drafts", "viewed", "notes", "refused", "submissions" }, store_merge.SECTIONS)
  end)
end)

describe("store_merge.overlay", function()
  it("lays every entry of `more` over `saved`: its rev wins an id both hold, the rest of each is kept", function()
    local out = store_merge.overlay(
      { drafts = { d1 = "s1", d2 = "s2" }, notes = { n = "sn" } },
      { drafts = { d2 = "m2", d3 = "m3" }, viewed = { ["src/a.lua"] = "mv" } }
    )
    eq({
      drafts = { d1 = "s1", d2 = "m2", d3 = "m3" },
      viewed = { ["src/a.lua"] = "mv" },
      notes = { n = "sn" },
      refused = {},
      submissions = {},
    }, out)
  end)

  it("answers every section present, also when neither side holds it", function()
    eq({ drafts = {}, viewed = {}, notes = {}, refused = {}, submissions = {} }, store_merge.overlay({}, {}))
  end)

  it("leaves out a key that is no section", function()
    local out = store_merge.overlay({ comments = { c = "r" } }, { schema = { x = "y" } })
    eq({ drafts = {}, viewed = {}, notes = {}, refused = {}, submissions = {} }, out)
  end)

  it("answers fresh tables and changes neither input", function()
    local saved, more = { drafts = { d1 = "s1" } }, { drafts = { d2 = "m2" } }
    local out = store_merge.overlay(saved, more)
    out.drafts.d9 = "x"
    eq({ drafts = { d1 = "s1" } }, saved)
    eq({ drafts = { d2 = "m2" } }, more)
  end)
end)

describe("store_merge.winners", function()
  ---A lost entry whose winner is stored under `rev`.
  local function entry(section, id, rev, deleted)
    local item = deleted and { rev = rev, at = 5, deleted = true }
      or { rev = rev, at = 5, deleted = false, value = file_draft(id) }
    return { section = section, id = id, item = item }
  end

  it("answers nothing for no lost entry", function()
    eq({}, store_merge.winners({}))
  end)

  it("answers each entry's winner rev under its section and id, a deleted winner's too", function()
    eq({
      drafts = { d1 = "w1", d2 = "w2" },
      notes = { n = "wn" },
    }, store_merge.winners({ entry("drafts", "d1", "w1"), entry("notes", "n", "wn", true), entry("drafts", "d2", "w2") }))
  end)

end)

describe("store_merge.adopt", function()
  ---A stored file whose save replaced d1 and deleted d2 blind, and my saved revs it never saw.
  local function replaced_blind()
    local base = base_doc()
    local theirs = edit(base, 25, { put(file_draft("d1", "theirs")), del("d2") }, { "t1", "t2" })
    local mine = { drafts = { d1 = "m-unseen-1", d2 = "m-unseen-2" }, viewed = { ["src/a.lua"] = "bv" } }
    return mine, theirs
  end

  it("answers what lost names, and my saved revs with each lost item's winner rev laid over them", function()
    local mine, theirs = replaced_blind()
    local adopted = store_merge.adopt(mine, theirs)
    eq(store_merge.lost(mine, theirs), adopted.lost)
    eq({
      drafts = { d1 = "t1", d2 = "t2" },
      viewed = { ["src/a.lua"] = "bv" },
      notes = {},
      refused = {},
      submissions = {},
    }, adopted.saved)
  end)

  it("reports each replaced item once: what it adopted loses nothing against the same file", function()
    local mine, theirs = replaced_blind()
    local adopted = store_merge.adopt(mine, theirs)
    eq(2, #adopted.lost)
    eq({}, store_merge.adopt(adopted.saved, theirs).lost)
  end)

  it("keeps my saved revs, every section present, when nothing was lost, and changes neither input", function()
    local base = base_doc()
    local mine = { drafts = { d1 = "b1" } }
    local adopted = store_merge.adopt(mine, base)
    eq({}, adopted.lost)
    eq({ drafts = { d1 = "b1" }, viewed = {}, notes = {}, refused = {}, submissions = {} }, adopted.saved)
    eq({ drafts = { d1 = "b1" } }, mine)
    eq(base_doc(), base)
  end)
end)

-- Properties ---------------------------------------------------------------------------------------

local IDS = { "a", "b", "c", "d" }
local PATHS = { "lua/a.lua", "lua/b.lua", "README.md" }
local PNOW = 10 -- the properties' clock: every item is written at 1..5, so none expires

---One random DocChange over a small key space, so the two sessions' changes collide on items.
local function gen_change(rand)
  local id = IDS[rand(#IDS)]
  local path = PATHS[rand(#PATHS)]
  local body = "v" .. rand(3)
  local pick = rand(8)
  if pick <= 2 then
    return put(file_draft(id, body))
  elseif pick == 3 then
    return del(id)
  elseif pick == 4 then
    return { kind = "put_viewed", viewed = viewed(path, string.rep(tostring(rand(3)), 40)) }
  elseif pick == 5 then
    return { kind = "delete_viewed", path = path }
  elseif pick == 6 then
    return { kind = "put_note", note = file_note(id, "n" .. body) }
  elseif pick == 7 then
    return { kind = "delete_note", id = id }
  end
  return { kind = "put_refused", refused = refused(id) }
end

---One to three batches of changes: a session's edits between two saves, each batch its own apply.
local function gen_batches(rand)
  local batches = {}
  for i = 1, rand(1, 3) do
    batches[i] = fx.gen_changes(rand, 5, gen_change)
  end
  return batches
end

---`doc` after each batch, applied in turn at `at` with fresh revs tagged `tag`.
local function apply_batches(doc, batches, tag, at)
  for _, changes in ipairs(batches) do
    doc = edit(doc, at, changes, fresh_revs(tag, #changes))
  end
  return doc
end

---A random stored base, two sessions' edits of it made concurrently (each loaded the base), and a
---third session's batches for edits made after loading what the first stored.
local function gen_concurrent(rand)
  local seed = fx.gen_changes(rand, 10, gen_change)
  local base = edit(review_doc.empty(KEY), 1, seed, fresh_revs("b", #seed))
  return {
    base = base,
    first = apply_batches(base, gen_batches(rand), "f", 2),
    second = apply_batches(base, gen_batches(rand), "s", 3),
    later = gen_batches(rand),
  }
end

---Each item's content, section -> key -> { deleted, value }: what a reader sees, revs aside.
local function content(doc)
  local out = {}
  for _, section in ipairs(SECTIONS) do
    out[section] = {}
    for k, item in pairs(doc[section]) do
      out[section][k] = { deleted = item.deleted, value = item.value }
    end
  end
  return out
end

---Whether `doc` edited section[k] since `base`.
local function edited(base, doc, section, k)
  local b, d = base[section][k], doc[section][k]
  return d ~= nil and (b == nil or b.rev ~= d.rev)
end

---The two saves in order: `first` saves over the base, then `second` over what `first` stored.
local function save_both(base, first, second)
  local one = store_merge.merge(base, first, base, PNOW)
  return one, store_merge.merge(base, second, one.doc, PNOW)
end

---Every item key of the documents, "section\0key" -> { section, key }.
local function all_keys(...)
  local keys = {}
  for _, doc in ipairs({ ... }) do
    for _, section in ipairs(SECTIONS) do
      for k in pairs(doc[section]) do
        keys[section .. "\0" .. k] = { section, k }
      end
    end
  end
  return keys
end

local SECTION_ORDER = {}
for i, s in ipairs(SECTIONS) do
  SECTION_ORDER[s] = i
end

---A set of { section, key } as entries in section order, then by id.
local function sorted_entries(set)
  local out = {}
  for _, e in pairs(set) do
    out[#out + 1] = { section = e[1], id = e[2] }
  end
  table.sort(out, function(x, y)
    if x.section ~= y.section then
      return SECTION_ORDER[x.section] < SECTION_ORDER[y.section]
    end
    return x.id < y.id
  end)
  return out
end

---`lost`'s entries as { section, id }, after checking each carries the item `doc` stores in its place.
local function lost_ids(entries, doc)
  local out = {}
  for i, e in ipairs(entries) do
    eq(doc[e.section][e.id], e.item, e.section .. "/" .. e.id .. ": the entry carries the stored item")
    out[i] = { section = e.section, id = e.id }
  end
  return out
end

describe("store_merge properties", function()
  it("disjoint edits commute: saved in either order, the stored file is the same", function()
    property(function(rand)
      local c = gen_concurrent(rand)
      -- the second session's edits, cut to the items the first did not edit
      local second = vim.deepcopy(c.second)
      for _, section in ipairs(SECTIONS) do
        for k in pairs(c.second[section]) do
          if edited(c.base, c.first, section, k) then
            second[section][k] = c.base[section][k]
          end
        end
      end
      c.second = second
      return c
    end, function(c)
      local f1, s1 = save_both(c.base, c.first, c.second)
      local s2, f2 = save_both(c.base, c.second, c.first)
      eq(s1.doc, f2.doc)
      eq({}, s1.conflicts)
      eq({}, f2.conflicts)
      for _, saved in ipairs({ f1.saved, s1.saved, s2.saved, f2.saved }) do
        eq({}, store_merge.lost(saved, s1.doc))
      end
    end)
  end)

  it("no item is lost and the later save wins: each item holds its last writer's content", function()
    property(gen_concurrent, function(c)
      local _, two = save_both(c.base, c.first, c.second)
      local want = content(c.base)
      for _, e in pairs(all_keys(c.first, c.second)) do
        local section, k = e[1], e[2]
        local writer = edited(c.base, c.second, section, k) and c.second
          or edited(c.base, c.first, section, k) and c.first
          or c.base
        local item = writer[section][k]
        want[section][k] = item and { deleted = item.deleted, value = item.value } or nil
      end
      eq(want, content(two.doc))
      assert_well_formed(two.doc)
    end)
  end)

  it("the earlier saver is told of exactly the items the later save overwrote with other content", function()
    property(gen_concurrent, function(c)
      local one, two = save_both(c.base, c.first, c.second)
      local overwritten = {}
      for slot, e in pairs(all_keys(c.first, c.second)) do
        local section, k = e[1], e[2]
        if edited(c.base, c.first, section, k) and edited(c.base, c.second, section, k) then
          local f, s = c.first[section][k], c.second[section][k]
          if f.deleted ~= s.deleted or not vim.deep_equal(f.value, s.value) then
            overwritten[slot] = e
          end
        end
      end
      eq(sorted_entries(overwritten), lost_ids(store_merge.lost(one.saved, two.doc), two.doc))
      eq({}, store_merge.adopt(store_merge.adopt(one.saved, two.doc).saved, two.doc).lost, "adopted, told once")
      eq(sorted_entries(overwritten), two.conflicts)
      eq({}, store_merge.lost(two.saved, two.doc), "the later saver loses nothing")
    end)
  end)

  it("an edit made after loading my save is never reported lost, however many edits it took", function()
    property(gen_concurrent, function(c)
      local one = store_merge.merge(c.base, c.first, c.base, PNOW)
      local later = apply_batches(one.doc, c.later, "l", 4)
      local two = store_merge.merge(one.doc, later, one.doc, PNOW)
      eq({}, store_merge.lost(one.saved, two.doc))
      eq({}, two.conflicts)
    end)
  end)

  it("edits saved one batch at a time on top of my save are never reported lost, and what they were made over blind always is", function()
    property(gen_concurrent, function(c)
      local one, two = save_both(c.base, c.first, c.second)
      local blind = lost_ids(store_merge.lost(one.saved, two.doc), two.doc)
      local seen, over_blind = one.doc, two.doc
      for _, batch in ipairs(c.later) do
        seen = store_merge.merge(seen, apply_batches(seen, { batch }, "l", 4), seen, PNOW).doc
        over_blind = store_merge.merge(over_blind, apply_batches(over_blind, { batch }, "o", 4), over_blind, PNOW).doc
      end
      eq({}, store_merge.lost(one.saved, seen))
      eq(blind, lost_ids(store_merge.lost(one.saved, over_blind), over_blind))
    end)
  end)

  it("a retried save changes nothing (idempotent)", function()
    property(gen_concurrent, function(c)
      local _, once = save_both(c.base, c.first, c.second)
      local twice = store_merge.merge(c.base, c.second, once.doc, PNOW)
      eq(once.doc, twice.doc)
      eq({}, twice.conflicts)
      eq(once.saved, twice.saved)
    end)
  end)

  it("merge never changes the documents it is given", function()
    property(gen_concurrent, function(c)
      local before = vim.deepcopy(c)
      store_merge.merge(c.base, c.first, c.second, PNOW)
      eq(before, c)
    end)
  end)

  it("GC drops exactly the tombstones older than 30 days and never a live item", function()
    property(function(rand)
      local c = gen_concurrent(rand)
      c.now = rand(1, 40) * DAY
      return c
    end, function(c)
      local plain = store_merge.merge(c.base, c.first, c.second, PNOW).doc
      local gc = store_merge.merge(c.base, c.first, c.second, c.now).doc
      for _, section in ipairs(SECTIONS) do
        for k, item in pairs(plain[section]) do
          local expired = item.deleted and c.now - item.at > 30 * DAY
          eq(not expired and item or nil, gc[section][k], section .. "/" .. k)
        end
      end
    end)
  end)
end)

-- AS-003: the merge a load and a save run, through the core, against the former shell path ---------------

-- The oracle: shell/store.lua's parse_saved, overlay and winners as they stood before they moved into
-- core/store_parse and core/store_merge, kept here only, so production has one copy (FR-009).
local former = {}

function former.parse_saved(ok, decoded)
  local saved, dropped = {}, {}
  local whole = (not ok and ("is not JSON: " .. tostring(decoded)))
    or (type(decoded) ~= "table" and "is not a table of saved revs")
    or nil
  local sections = whole and {} or decoded
  for _, section in ipairs(SECTIONS) do
    saved[section] = {}
    local node = sections[section]
    if whole or (node ~= nil and type(node) ~= "table") then
      dropped[#dropped + 1] = { kind = "section", section = section, reason = whole or "is not a table of saved revs" }
    end
    for id, rev in pairs(type(node) == "table" and node or {}) do
      if type(id) == "string" and type(rev) == "string" then
        saved[section][id] = rev
      else
        dropped[#dropped + 1] = { kind = "item", section = section, id = tostring(id), reason = "is not a saved rev" }
      end
    end
  end
  return saved, dropped
end

function former.overlay(saved, more)
  local out = {}
  for _, section in ipairs(SECTIONS) do
    out[section] = vim.tbl_extend("force", {}, saved[section] or {}, more[section] or {})
  end
  return out
end

function former.winners(entries)
  local out = {}
  for _, e in ipairs(entries) do
    out[e.section] = out[e.section] or {}
    out[e.section][e.id] = e.item.rev
  end
  return out
end

---What the shell composed on every load and save: the lost entries, and the saved revs with their winners.
function former.adopt(saved, theirs)
  local lost = store_merge.lost(saved, theirs)
  return { lost = lost, saved = former.overlay(saved, former.winners(lost)) }
end

local core = { parse_saved = require("lookout.core.store_parse").parse_saved, overlay = store_merge.overlay, adopt = store_merge.adopt }

---What the store decides on a load and on a save, as JSON bytes, through `rules`: the saved revs it reads
---from the writer's file, what it drops, the lost entries, the document it writes and the revs it keeps.
local function store_decisions(rules, c)
  local saved, dropped = rules.parse_saved(c.decoded_ok, c.decoded)
  -- each a store's first call after a restart: a load, or a save, reads the saved revs from the file
  local adopted = rules.adopt(saved, c.theirs)
  local merged = store_merge.merge(c.base, c.mine, c.theirs, PNOW)
  local kept = c.written and rules.overlay(adopted.saved, merged.saved) or adopted.saved
  return {
    saved = vim.json.encode(saved),
    dropped = vim.json.encode(dropped),
    lost = vim.json.encode(adopted.lost),
    load = vim.json.encode(adopted.saved),
    doc = vim.json.encode(merged.doc),
    save = vim.json.encode({ kept = kept, conflicts = merged.conflicts }),
  }
end

---A writer's saved revs file after its save of `first`, as bytes, now and then corrupted.
local function saved_file(rand, revs)
  local pick = rand(6)
  if pick == 1 then
    return "not json"
  elseif pick == 2 then
    revs = vim.deepcopy(revs)
    revs[SECTIONS[rand(#SECTIONS)]] = rand(2) == 1 and 42 or { bad = 7, [1] = "r" }
  end
  return vim.json.encode(revs)
end

describe("AS-003: stored files merge through the core as they did through the shell", function()
  it("AS-003: two sessions' versions merge to byte-identical results through core/store_parse and core/store_merge", function()
    property(50, function(rand)
      local c = gen_concurrent(rand)
      local one, two = save_both(c.base, c.first, c.second)
      local decoded_ok, decoded = pcall(vim.json.decode, saved_file(rand, one.saved), { luanil = { object = true, array = true } })
      return {
        decoded_ok = decoded_ok,
        decoded = decoded,
        base = one.doc,
        mine = apply_batches(one.doc, c.later, "l", 4),
        theirs = two.doc,
        written = rand(4) > 1,
      }
    end, function(c)
      eq(store_decisions(former, c), store_decisions(core, c))
    end)
  end)
end)
