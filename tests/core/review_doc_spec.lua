-- core/review_doc: the review document's pure edits (AD-4, AD-5, AD-24). Items are live
-- {rev, prev_rev, at, deleted = false, value} or tombstones {rev, prev_rev, at, deleted = true};
-- `apply` folds DocChanges, `claim` is the compare-and-swap before a submission, `settle` ends one.

local review_doc = require("lookout.core.review_doc")

local KEY = { kind = "pr", n = 7 }
local SHA = string.rep("a", 40)
local SECTIONS = { "drafts", "viewed", "notes", "refused", "submissions" }

local function stamp(now, ...)
  return { now = now, rev_ids = { ... } }
end

local function draft(id, body)
  return { kind = "file", id = id, path = "src/a.lua", side = "RIGHT", commit = SHA, body = body or ("body of " .. id) }
end

local function viewed(path, blob)
  return { path = path, blob = blob or SHA }
end

local function note(id, body)
  return { kind = "file", id = id, path = "src/a.lua", rev = { kind = "worktree" }, body = body or ("note " .. id) }
end

local function refused(id)
  return { id = id, thread_id = "T_" .. id, action = "reply", text = "text " .. id, reason = "rate limited" }
end

local function record(id, draft_revs)
  return {
    id = id,
    login = "octo",
    pr = 7,
    commit = SHA,
    event = "COMMENT",
    body = "",
    inline_count = vim.tbl_count(draft_revs),
    draft_revs = draft_revs,
    fingerprint = "fp-" .. id,
    started_at = 1000,
    settle_until = 1061,
  }
end

---A document holding the given drafts, each written by its own apply (rev "d-<id>").
local function doc_with_drafts(ids)
  local doc = review_doc.empty(KEY)
  for _, id in ipairs(ids) do
    doc = review_doc.apply(doc, { { kind = "put_draft", draft = draft(id) } }, stamp(10, "d-" .. id))
  end
  return doc
end

---Live items only, as section -> key -> value.
local function live_values(doc)
  local out = {}
  for _, section in ipairs(SECTIONS) do
    out[section] = {}
    for k, item in pairs(doc[section]) do
      if not item.deleted then
        out[section][k] = item.value
      end
    end
  end
  return out
end

local function live_records(doc)
  local out = {}
  for _, item in pairs(doc.submissions) do
    if not item.deleted then
      out[#out + 1] = item.value
    end
  end
  return out
end

---Every item is a live item with a value under its own key, or a tombstone without one.
local function assert_well_formed(doc)
  eq(1, doc.schema, "schema")
  for _, section in ipairs(SECTIONS) do
    truthy(type(doc[section]) == "table", "section " .. section)
    for k, item in pairs(doc[section]) do
      local where = section .. "[" .. tostring(k) .. "]"
      truthy(type(item.rev) == "string", where .. " has no rev")
      truthy(type(item.at) == "number", where .. " has no at")
      truthy(item.prev_rev == nil or type(item.prev_rev) == "string", where .. " prev_rev")
      truthy(item.prev_rev ~= item.rev, where .. ": prev_rev names the rev it replaced, never its own")
      if item.deleted == true then
        eq(nil, item.value, where .. ": a tombstone carries no value")
      else
        eq(false, item.deleted, where .. " deleted flag")
        truthy(item.value ~= nil, where .. ": a live item carries a value")
        eq(k, review_doc.key_of(section, item.value), where .. " key")
      end
    end
  end
end

describe("review_doc.empty", function()
  it("is schema 1 with the key and five empty sections", function()
    eq(
      { schema = 1, key = KEY, drafts = {}, viewed = {}, notes = {}, refused = {}, submissions = {} },
      review_doc.empty(KEY)
    )
  end)

  it("gives a fresh document per call", function()
    local a, b = review_doc.empty(KEY), review_doc.empty(KEY)
    truthy(a.drafts ~= b.drafts, "sections are not shared between documents")
  end)
end)

describe("review_doc.key_of", function()
  it("keys a draft, note, refused reply and submission record by id", function()
    eq("d1", review_doc.key_of("drafts", draft("d1")))
    eq("n1", review_doc.key_of("notes", note("n1")))
    eq("x1", review_doc.key_of("refused", refused("x1")))
    eq("s1", review_doc.key_of("submissions", record("s1", {})))
  end)

  it("keys a viewed mark by its path", function()
    eq("lua/x.lua", review_doc.key_of("viewed", viewed("lua/x.lua")))
  end)

  it("refuses a section the document does not have", function()
    local ok, e = pcall(review_doc.key_of, "threads", { id = "t" })
    eq(false, ok)
    truthy(tostring(e):find('no section "threads"', 1, true), tostring(e))
  end)

  it("refuses a value without a string key in its section's key field", function()
    local ok, e = pcall(review_doc.key_of, "drafts", { body = "no id" })
    eq(false, ok)
    truthy(tostring(e):find('a drafts value has no string "id"', 1, true), tostring(e))
    ok, e = pcall(review_doc.key_of, "viewed", { path = 7 })
    eq(false, ok)
    truthy(tostring(e):find('a viewed value has no string "path"', 1, true), tostring(e))
  end)
end)

describe("review_doc.apply", function()
  it("puts a new draft as a live item stamped with the change's rev and time", function()
    local d = draft("d1")
    local doc = review_doc.apply(review_doc.empty(KEY), { { kind = "put_draft", draft = d } }, stamp(100, "r1"))
    eq({ rev = "r1", at = 100, deleted = false, value = d }, doc.drafts.d1)
  end)

  it("records the replaced rev as prev_rev when a draft is edited", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.apply(doc, { { kind = "put_draft", draft = draft("d1", "edited") } }, stamp(200, "r2"))
    eq({ rev = "r2", prev_rev = "d-d1", at = 200, deleted = false, value = draft("d1", "edited") }, doc.drafts.d1)
  end)

  it("leaves an item alone when the put value equals the live one", function()
    local doc = doc_with_drafts({ "d1" })
    local after = review_doc.apply(doc, { { kind = "put_draft", draft = draft("d1") } }, stamp(200, "r2"))
    eq(doc.drafts.d1, after.drafts.d1)
  end)

  it("tombstones a deleted draft, dropping its value", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.apply(doc, { { kind = "delete_draft", id = "d1" } }, stamp(300, "r3"))
    eq({ rev = "r3", prev_rev = "d-d1", at = 300, deleted = true }, doc.drafts.d1)
  end)

  it("creates nothing when deleting an absent item and keeps an existing tombstone", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.apply(doc, { { kind = "delete_draft", id = "d1" } }, stamp(300, "r3"))
    local after = review_doc.apply(
      doc,
      { { kind = "delete_draft", id = "d1" }, { kind = "delete_draft", id = "nope" } },
      stamp(400, "r4", "r5")
    )
    eq(doc, after)
  end)

  it("revives a tombstoned item with prev_rev naming the tombstone", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.apply(doc, { { kind = "delete_draft", id = "d1" } }, stamp(300, "r3"))
    doc = review_doc.apply(doc, { { kind = "put_draft", draft = draft("d1", "again") } }, stamp(400, "r4"))
    eq({ rev = "r4", prev_rev = "r3", at = 400, deleted = false, value = draft("d1", "again") }, doc.drafts.d1)
  end)

  it("routes every DocChange kind to its section under key_of", function()
    local changes = {
      { kind = "put_draft", draft = draft("d1") },
      { kind = "put_viewed", viewed = viewed("lua/v.lua") },
      { kind = "put_note", note = note("n1") },
      { kind = "put_refused", refused = refused("x1") },
    }
    local doc = review_doc.apply(review_doc.empty(KEY), changes, stamp(1, "a", "b", "c", "d"))
    eq({
      drafts = { d1 = draft("d1") },
      viewed = { ["lua/v.lua"] = viewed("lua/v.lua") },
      notes = { n1 = note("n1") },
      refused = { x1 = refused("x1") },
      submissions = {},
    }, live_values(doc))
    eq({ "a", "b", "c", "d" }, { doc.drafts.d1.rev, doc.viewed["lua/v.lua"].rev, doc.notes.n1.rev, doc.refused.x1.rev })

    local deletes = {
      { kind = "delete_draft", id = "d1" },
      { kind = "delete_viewed", path = "lua/v.lua" },
      { kind = "delete_note", id = "n1" },
      { kind = "delete_refused", id = "x1" },
    }
    doc = review_doc.apply(doc, deletes, stamp(2, "e", "f", "g", "h"))
    eq({ drafts = {}, viewed = {}, notes = {}, refused = {}, submissions = {} }, live_values(doc))
    eq(true, doc.drafts.d1.deleted and doc.viewed["lua/v.lua"].deleted and doc.notes.n1.deleted and doc.refused.x1.deleted)
  end)

  it("gives the i-th change the i-th rev id, chaining two edits of one item", function()
    local doc = review_doc.apply(
      review_doc.empty(KEY),
      { { kind = "put_draft", draft = draft("d1", "one") }, { kind = "put_draft", draft = draft("d1", "two") } },
      stamp(5, "r1", "r2")
    )
    eq({ rev = "r2", prev_rev = "r1", at = 5, deleted = false, value = draft("d1", "two") }, doc.drafts.d1)
  end)

  it("never changes the document it is given", function()
    local doc = doc_with_drafts({ "d1", "d2" })
    local before = vim.deepcopy(doc)
    review_doc.apply(doc, {
      { kind = "put_draft", draft = draft("d1", "x") },
      { kind = "delete_draft", id = "d2" },
      { kind = "put_viewed", viewed = viewed("p") },
    }, stamp(9, "r1", "r2", "r3"))
    eq(before, doc)
  end)

  it("keeps an empty change list as the same document", function()
    local doc = doc_with_drafts({ "d1" })
    eq(doc, review_doc.apply(doc, {}, stamp(9)))
  end)

  it("refuses a stamp with fewer rev ids than changes", function()
    local ok, e = pcall(review_doc.apply, review_doc.empty(KEY), { { kind = "put_draft", draft = draft("d1") } }, stamp(1))
    eq(false, ok)
    truthy(tostring(e):find("1 changes need 1 rev ids, the stamp has 0", 1, true), tostring(e))
  end)

  it("refuses a delete_* change without a string key, naming the change kind", function()
    for kind, field in pairs({ delete_draft = "id", delete_viewed = "path", delete_note = "id", delete_refused = "id" }) do
      for _, bad in ipairs({ {}, { [field] = 42 } }) do
        local change = vim.tbl_extend("force", { kind = kind }, bad)
        local ok, e = pcall(review_doc.apply, doc_with_drafts({ "d1" }), { change }, stamp(1, "r"))
        eq(false, ok, kind)
        truthy(tostring(e):find(('%s change has no string "%s"'):format(kind, field), 1, true), tostring(e))
      end
    end
  end)

  it("refuses a put_* change whose value has no string key, naming the change kind", function()
    local puts = {
      put_draft = { "draft", "id", draft("d1") },
      put_viewed = { "viewed", "path", viewed("lua/v.lua") },
      put_note = { "note", "id", note("n1") },
      put_refused = { "refused", "id", refused("x1") },
    }
    for kind, spec in pairs(puts) do
      local value_field, key_field, value = unpack(spec)
      local keyless = vim.deepcopy(value)
      keyless[key_field] = nil
      local ok, e = pcall(review_doc.apply, review_doc.empty(KEY), { { kind = kind, [value_field] = keyless } }, stamp(1, "r"))
      eq(false, ok, kind)
      truthy(tostring(e):find(('%s change has no string "%s"'):format(kind, key_field), 1, true), tostring(e))
    end
  end)

  it("refuses a put_* change without its value, naming the change kind", function()
    for kind, field in pairs({ put_draft = "draft", put_viewed = "viewed", put_note = "note", put_refused = "refused" }) do
      local ok, e = pcall(review_doc.apply, review_doc.empty(KEY), { { kind = kind } }, stamp(1, "r"))
      eq(false, ok, kind)
      truthy(tostring(e):find(('%s change has no "%s" value'):format(kind, field), 1, true), tostring(e))
    end
  end)

  it("refuses a change kind outside DocChange", function()
    local ok, e = pcall(review_doc.apply, review_doc.empty(KEY), { { kind = "put_thread", id = "t" } }, stamp(1, "r"))
    eq(false, ok)
    truthy(tostring(e):find('unknown DocChange kind "put_thread"', 1, true), tostring(e))
  end)
end)

describe("review_doc.claim", function()
  it("claims a new record when none is live and its drafts are at the planned revs", function()
    local doc = doc_with_drafts({ "d1", "d2" })
    local rec = record("s1", { d1 = "d-d1", d2 = "d-d2" })
    local out = review_doc.claim(doc, { kind = "new", record = rec }, stamp(50, "c1"))
    eq("claimed", out.kind)
    eq({ rev = "c1", at = 50, deleted = false, value = rec }, out.doc.submissions.s1)
    eq(doc.drafts, out.doc.drafts)
  end)

  it("answers record_exists with the live record and the unchanged document", function()
    local doc = doc_with_drafts({ "d1" })
    local first = record("s1", { d1 = "d-d1" })
    doc = review_doc.claim(doc, { kind = "new", record = first }, stamp(50, "c1")).doc
    local out = review_doc.claim(doc, { kind = "new", record = record("s2", { d1 = "d-d1" }) }, stamp(60, "c2"))
    eq({ kind = "record_exists", existing = first, doc = doc }, out)
  end)

  it("answers drafts_changed when a planned draft was edited or deleted since", function()
    local doc = doc_with_drafts({ "d1", "d2" })
    doc = review_doc.apply(doc, { { kind = "put_draft", draft = draft("d1", "edited") } }, stamp(20, "e1"))
    local edited = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1"))
    eq({ kind = "drafts_changed", doc = doc }, edited)

    doc = review_doc.apply(doc, { { kind = "delete_draft", id = "d2" } }, stamp(21, "e2"))
    local deleted = review_doc.claim(doc, { kind = "new", record = record("s1", { d2 = "d-d2" }) }, stamp(50, "c1"))
    eq({ kind = "drafts_changed", doc = doc }, deleted)

    local absent = review_doc.claim(doc, { kind = "new", record = record("s1", { zz = "r" }) }, stamp(50, "c1"))
    eq({ kind = "drafts_changed", doc = doc }, absent)
  end)

  it("replaces the expected live record, tombstoning it in the same write", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1")).doc
    local rec = record("s2", { d1 = "d-d1" })
    local out = review_doc.claim(doc, { kind = "replace", expected_id = "s1", record = rec }, stamp(90, "c2"))
    eq("claimed", out.kind)
    eq({ rev = "c2", prev_rev = "c1", at = 90, deleted = true }, out.doc.submissions.s1)
    eq({ rev = "c2", at = 90, deleted = false, value = rec }, out.doc.submissions.s2)
  end)

  it("a replace reusing the expected id leaves that id live with prev_rev naming the replaced rev", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1")).doc
    local rec = record("s1", {})
    local out = review_doc.claim(doc, { kind = "replace", expected_id = "s1", record = rec }, stamp(90, "c2"))
    eq({ rev = "c2", prev_rev = "c1", at = 90, deleted = false, value = rec }, out.doc.submissions.s1)
  end)

  it("answers record_changed without existing when the expected record was settled", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1")).doc
    doc = review_doc.settle(doc, { kind = "rejected", record_id = "s1" }, stamp(60, "t1"))
    local out = review_doc.claim(
      doc,
      { kind = "replace", expected_id = "s1", record = record("s2", { d1 = "d-d1" }) },
      stamp(90, "c2")
    )
    eq({ kind = "record_changed", doc = doc }, out)
  end)

  it("answers record_changed with the other session's record when it replaced first", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1")).doc
    local theirs = record("s2", { d1 = "d-d1" })
    doc = review_doc.claim(doc, { kind = "replace", expected_id = "s1", record = theirs }, stamp(90, "c2")).doc
    local out = review_doc.claim(
      doc,
      { kind = "replace", expected_id = "s1", record = record("s3", { d1 = "d-d1" }) },
      stamp(91, "c3")
    )
    eq({ kind = "record_changed", existing = theirs, doc = doc }, out)
  end)

  it("answers drafts_changed on a replace whose drafts moved on", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1")).doc
    doc = review_doc.apply(doc, { { kind = "put_draft", draft = draft("d1", "edited") } }, stamp(60, "e1"))
    local out = review_doc.claim(
      doc,
      { kind = "replace", expected_id = "s1", record = record("s2", { d1 = "d-d1" }) },
      stamp(90, "c2")
    )
    eq({ kind = "drafts_changed", doc = doc }, out)
  end)

  it("cannot re-send drafts a posted settle removed", function()
    local doc = doc_with_drafts({ "d1" })
    doc = review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1" }) }, stamp(50, "c1")).doc
    doc = review_doc.settle(doc, { kind = "posted", record_id = "s1" }, stamp(60, "t1"))
    local out = review_doc.claim(doc, { kind = "new", record = record("s2", { d1 = "d-d1" }) }, stamp(70, "c2"))
    eq({ kind = "drafts_changed", doc = doc }, out)
  end)

  it("refuses a stamp without a rev id", function()
    local ok, e = pcall(review_doc.claim, review_doc.empty(KEY), { kind = "new", record = record("s1", {}) }, stamp(1))
    eq(false, ok)
    truthy(tostring(e):find("the stamp has no rev id", 1, true), tostring(e))
  end)

  it("refuses a claim kind outside SubmissionClaim", function()
    local ok, e = pcall(review_doc.claim, review_doc.empty(KEY), { kind = "force", record = record("s1", {}) }, stamp(1, "r"))
    eq(false, ok)
    truthy(tostring(e):find('unknown SubmissionClaim kind "force"', 1, true), tostring(e))
  end)
end)

describe("review_doc.settle", function()
  ---d1 and d2 sent in s1; d3 never sent.
  local function sent()
    local doc = doc_with_drafts({ "d1", "d2", "d3" })
    return review_doc.claim(doc, { kind = "new", record = record("s1", { d1 = "d-d1", d2 = "d-d2" }) }, stamp(50, "c1"))
      .doc
  end

  it("posted tombstones the record and each sent draft still at its sent rev", function()
    local doc = review_doc.settle(sent(), { kind = "posted", record_id = "s1" }, stamp(70, "t1"))
    eq({ rev = "t1", prev_rev = "c1", at = 70, deleted = true }, doc.submissions.s1)
    eq({ rev = "t1", prev_rev = "d-d1", at = 70, deleted = true }, doc.drafts.d1)
    eq({ rev = "t1", prev_rev = "d-d2", at = 70, deleted = true }, doc.drafts.d2)
    eq({ d3 = draft("d3") }, live_values(doc).drafts)
  end)

  it("posted keeps a draft edited during the send, with its new text", function()
    local doc = review_doc.apply(sent(), { { kind = "put_draft", draft = draft("d1", "edited") } }, stamp(60, "e1"))
    doc = review_doc.settle(doc, { kind = "posted", record_id = "s1" }, stamp(70, "t1"))
    eq({ rev = "e1", prev_rev = "d-d1", at = 60, deleted = false, value = draft("d1", "edited") }, doc.drafts.d1)
    eq(true, doc.drafts.d2.deleted)
  end)

  it("posted leaves a sent draft deleted meanwhile as its tombstone", function()
    local doc = review_doc.apply(sent(), { { kind = "delete_draft", id = "d2" } }, stamp(60, "e1"))
    local tomb = doc.drafts.d2
    doc = review_doc.settle(doc, { kind = "posted", record_id = "s1" }, stamp(70, "t1"))
    eq(tomb, doc.drafts.d2)
  end)

  it("rejected tombstones only the record, keeping every draft", function()
    local before = sent()
    local doc = review_doc.settle(before, { kind = "rejected", record_id = "s1" }, stamp(70, "t1"))
    eq({ rev = "t1", prev_rev = "c1", at = 70, deleted = true }, doc.submissions.s1)
    eq(before.drafts, doc.drafts)
  end)

  it("changes nothing for a record that is not live", function()
    local doc = review_doc.settle(sent(), { kind = "rejected", record_id = "s1" }, stamp(70, "t1"))
    eq(doc, review_doc.settle(doc, { kind = "posted", record_id = "s1" }, stamp(80, "t2")))
    eq(doc, review_doc.settle(doc, { kind = "posted", record_id = "never" }, stamp(80, "t2")))
  end)

  it("never removes a later record", function()
    local doc = sent()
    doc = review_doc.claim(doc, { kind = "replace", expected_id = "s1", record = record("s2", { d3 = "d-d3" }) }, stamp(80, "c2"))
      .doc
    local after = review_doc.settle(doc, { kind = "posted", record_id = "s1" }, stamp(90, "t1"))
    eq(doc, after)
    eq(false, after.submissions.s2.deleted)
  end)

  it("never changes the document it is given", function()
    local doc = sent()
    local before = vim.deepcopy(doc)
    review_doc.settle(doc, { kind = "posted", record_id = "s1" }, stamp(70, "t1"))
    eq(before, doc)
  end)

  it("refuses a settle kind outside SubmissionSettle", function()
    local ok, e = pcall(review_doc.settle, sent(), { kind = "cancelled", record_id = "s1" }, stamp(1, "r"))
    eq(false, ok)
    truthy(tostring(e):find('unknown SubmissionSettle kind "cancelled"', 1, true), tostring(e))
  end)
end)

-- Properties ---------------------------------------------------------------------------------------

local IDS = { "a", "b", "c", "d" }
local PATHS = { "lua/a.lua", "lua/b.lua", "README.md" }

---One random DocChange over a small key space, so changes collide on items.
local function gen_change(rand)
  local id = IDS[rand(#IDS)]
  local path = PATHS[rand(#PATHS)]
  local body = "v" .. rand(3)
  local pick = rand(8)
  if pick == 1 then
    return { kind = "put_draft", draft = draft(id, body) }
  elseif pick == 2 then
    return { kind = "delete_draft", id = id }
  elseif pick == 3 then
    return { kind = "put_viewed", viewed = viewed(path, string.rep(tostring(rand(3)), 40)) }
  elseif pick == 4 then
    return { kind = "delete_viewed", path = path }
  elseif pick == 5 then
    return { kind = "put_note", note = note(id, body) }
  elseif pick == 6 then
    return { kind = "delete_note", id = id }
  elseif pick == 7 then
    return { kind = "put_refused", refused = refused(id .. body) }
  end
  return { kind = "delete_refused", id = id .. body }
end

local CHANGE_TARGET = {
  put_draft = { "drafts", "draft" },
  delete_draft = { "drafts" },
  put_viewed = { "viewed", "viewed" },
  delete_viewed = { "viewed" },
  put_note = { "notes", "note" },
  delete_note = { "notes" },
  put_refused = { "refused", "refused" },
  delete_refused = { "refused" },
}

---The section and key a change addresses, and its value (nil for a delete).
local function target_of(change)
  local section, field = unpack(CHANGE_TARGET[change.kind])
  if field then
    return section, review_doc.key_of(section, change[field]), change[field]
  end
  return section, change.path or change.id, nil
end

local rev_counter = 0
local function fresh_revs(n)
  local ids = {}
  for i = 1, n do
    rev_counter = rev_counter + 1
    ids[i] = "g" .. rev_counter
  end
  return ids
end

local function gen_changes(rand, max)
  local changes = {}
  for i = 1, rand(0, max) do
    changes[i] = gen_change(rand)
  end
  return changes
end

---A document reached through apply from empty, plus a change list to apply to it.
local function gen_doc_and_changes(rand)
  local seed = gen_changes(rand, 12)
  local doc = review_doc.apply(review_doc.empty(KEY), seed, { now = 1, rev_ids = fresh_revs(#seed) })
  local changes = gen_changes(rand, 8)
  return { doc = doc, changes = changes, stamp = { now = 2, rev_ids = fresh_revs(#changes) } }
end

describe("review_doc properties", function()
  it("apply never throws and yields only well-formed items", function()
    property(gen_doc_and_changes, function(c)
      assert_well_formed(review_doc.apply(c.doc, c.changes, c.stamp))
    end)
  end)

  it("apply never changes the document it is given", function()
    property(gen_doc_and_changes, function(c)
      local before = vim.deepcopy(c.doc)
      review_doc.apply(c.doc, c.changes, c.stamp)
      eq(before, c.doc)
    end)
  end)

  it("apply leaves each touched item as its last change says and every other item as it was", function()
    property(gen_doc_and_changes, function(c)
      local out = review_doc.apply(c.doc, c.changes, c.stamp)
      local last = {} -- section .. "\0" .. key -> { value } as the last change says
      for i = #c.changes, 1, -1 do
        local section, key, value = target_of(c.changes[i])
        local slot = section .. "\0" .. key
        if last[slot] == nil then
          last[slot] = { section = section, key = key, value = value }
        end
      end
      for _, section in ipairs(SECTIONS) do
        for key, item in pairs(c.doc[section]) do
          if last[section .. "\0" .. key] == nil then
            truthy(rawequal(item, out[section][key]), section .. "." .. key .. " was untouched yet changed")
          end
        end
      end
      for _, want in pairs(last) do
        local got = out[want.section][want.key]
        if want.value == nil then
          truthy(got == nil or got.deleted, want.section .. "." .. want.key .. " should be deleted")
        else
          eq(want.value, got and not got.deleted and got.value, want.section .. "." .. want.key)
        end
      end
    end)
  end)

  -- apply writes its changes in order and judges each write against the document the earlier changes
  -- left, so an edit followed by its revert is two real writes: the item ends with its old content
  -- under a new rev. The stamp contract is per change, not per net difference.
  it("apply stamps an item only from a change that addresses it, and stamps every net change", function()
    property(gen_doc_and_changes, function(c)
      local out = review_doc.apply(c.doc, c.changes, c.stamp)
      local index_of = {} -- rev id -> the index of the change it was issued to
      for i, id in ipairs(c.stamp.rev_ids) do
        index_of[id] = i
      end
      local touched = {} -- section .. "\0" .. key -> true when some change addresses it
      for _, change in ipairs(c.changes) do
        local section, key = target_of(change)
        touched[section .. "\0" .. key] = true
      end
      for _, section in ipairs(SECTIONS) do
        for key, item in pairs(out[section]) do
          local what = section .. "." .. key
          local old = c.doc[section][key]
          local kept = old ~= nil and old.rev == item.rev
          if not touched[section .. "\0" .. key] then
            truthy(kept, what .. ": an item no change addresses keeps its rev")
          elseif kept then
            eq(old, item, what .. ": an item that keeps its rev keeps all of it")
          else
            local i = index_of[item.rev]
            truthy(i, what .. ": a rewritten item takes a rev from the stamp")
            local section_i, key_i = target_of(c.changes[i])
            eq({ section, key }, { section_i, key_i }, what .. ": its rev was issued to a change that addresses it")
            eq(c.stamp.now, item.at, what .. " at")
          end
          local same = old ~= nil and old.deleted == item.deleted and vim.deep_equal(old.value, item.value)
          truthy(same or not kept, what .. ": an item whose content changed takes a new rev")
        end
      end
    end)
  end)

  it("apply of an edit and its revert in one call stamps the revert", function()
    local doc = review_doc.apply(review_doc.empty(KEY), { { kind = "put_draft", draft = draft("a") } }, stamp(1, "r1"))
    doc = review_doc.apply(doc, { { kind = "delete_draft", id = "a" } }, stamp(2, "r2"))
    local out = review_doc.apply(doc, {
      { kind = "put_draft", draft = draft("a") },
      { kind = "delete_draft", id = "a" },
    }, stamp(3, "r3", "r4"))
    eq({ rev = "r4", prev_rev = "r3", at = 3, deleted = true }, out.drafts.a)
  end)

  it("apply of one change twice equals applying it once", function()
    property(function(rand)
      local c = gen_doc_and_changes(rand)
      return { doc = c.doc, change = gen_change(rand) }
    end, function(c)
      local once = review_doc.apply(c.doc, { c.change }, { now = 3, rev_ids = fresh_revs(1) })
      eq(once, review_doc.apply(once, { c.change }, { now = 4, rev_ids = fresh_revs(1) }))
    end)
  end)

  -- Claim and settle interleavings: two sessions' worth of claims, settles and draft edits on one
  -- document, in random order. Model: the (draft, rev) pairs a posted settle removed.
  local DRAFT_IDS = { "a", "b", "c" }

  local function live_rev(doc, id)
    local item = doc.drafts[id]
    return item and not item.deleted and item.rev or nil
  end

  ---Draft revs a session might plan from: current, or a stale rev it read earlier.
  local function gen_plan(rand, doc, seen)
    local revs = {}
    for _, id in ipairs(DRAFT_IDS) do
      if rand(3) > 1 then
        local current = live_rev(doc, id)
        local stale = seen[id] and seen[id][rand(#seen[id])]
        local rev = (rand(4) == 1 or not current) and stale or current
        if rev then
          revs[id] = rev
        end
      end
    end
    return revs
  end

  local record_counter = 0
  local function gen_step(rand, doc, seen)
    local pick = rand(7)
    local live = live_records(doc)[1]
    if pick <= 2 then
      record_counter = record_counter + 1
      return { kind = "claim", claim = { kind = "new", record = record("r" .. record_counter, gen_plan(rand, doc, seen)) } }
    elseif pick == 3 then
      record_counter = record_counter + 1
      local expected = (live and rand(3) > 1) and live.id or ("r" .. rand(record_counter))
      local rec = record("r" .. record_counter, gen_plan(rand, doc, seen))
      return { kind = "claim", claim = { kind = "replace", expected_id = expected, record = rec } }
    elseif pick <= 5 then
      local id = (live and rand(4) > 1) and live.id or ("r" .. rand(math.max(1, record_counter)))
      return { kind = "settle", settle = { kind = rand(2) == 1 and "posted" or "rejected", record_id = id } }
    elseif pick == 6 then
      return { kind = "apply", changes = { { kind = "put_draft", draft = draft(DRAFT_IDS[rand(#DRAFT_IDS)], "v" .. rand(9)) } } }
    end
    return { kind = "apply", changes = { { kind = "delete_draft", id = DRAFT_IDS[rand(#DRAFT_IDS)] } } }
  end

  local function remember_revs(doc, seen)
    for _, id in ipairs(DRAFT_IDS) do
      local rev = live_rev(doc, id)
      if rev then
        seen[id] = seen[id] or {}
        seen[id][#seen[id] + 1] = rev
      end
    end
  end

  ---Runs a random interleaving, checking the step invariants as it goes; returns the trace.
  local function run_interleaving(rand, check)
    local doc = review_doc.apply(
      review_doc.empty(KEY),
      vim.tbl_map(function(id)
        return { kind = "put_draft", draft = draft(id) }
      end, DRAFT_IDS),
      { now = 1, rev_ids = fresh_revs(#DRAFT_IDS) }
    )
    local seen = {}
    remember_revs(doc, seen)
    for t = 1, rand(5, 25) do
      local step = gen_step(rand, doc, seen)
      local st = { now = 100 + t, rev_ids = fresh_revs(step.changes and #step.changes or 1) }
      local before = doc
      if step.kind == "claim" then
        local out = review_doc.claim(doc, step.claim, st)
        check.claim(before, step.claim, out)
        doc = out.doc
      elseif step.kind == "settle" then
        doc = review_doc.settle(doc, step.settle, st)
        check.settle(before, step.settle, doc)
      else
        doc = review_doc.apply(doc, step.changes, st)
      end
      truthy(#live_records(doc) <= 1, "more than one live submission record")
      assert_well_formed(doc)
      remember_revs(doc, seen)
    end
  end

  it("claims and settles keep at most one live record and never send a posted draft again", function()
    property(function(rand)
      return { seed = rand(1, 2 ^ 30) }
    end, function(c)
      math.randomseed(c.seed) -- the interleaving replays from the case's seed
      local posted = {} -- draft id .. "@" .. rev -> true
      run_interleaving(math.random, {
        claim = function(before, claim, out)
          if out.kind == "claimed" then
            for id, rev in pairs(claim.record.draft_revs) do
              truthy(not posted[id .. "@" .. rev], "won a claim re-sending posted draft " .. id .. "@" .. rev)
              eq(rev, live_rev(before, id), "a won claim's draft " .. id .. " is live at its planned rev")
            end
            eq({ claim.record }, live_records(out.doc), "the claimed record is the one live record")
          else
            eq(before, out.doc, out.kind .. " leaves the document as it was")
          end
        end,
        settle = function(before, settle, after)
          local item = before.submissions[settle.record_id]
          if not item or item.deleted then
            eq(before, after, "settling a record that is not live changes nothing")
            return
          end
          for id, old in pairs(before.drafts) do
            local new = after.drafts[id]
            if not vim.deep_equal(old, new) then
              eq("posted", settle.kind, "only a posted settle removes drafts")
              eq(item.value.draft_revs[id], old.rev, "a settle removed draft " .. id .. " whose rev differs from the sent one")
              posted[id .. "@" .. old.rev] = true
            end
          end
          for rid, old in pairs(before.submissions) do
            if rid ~= settle.record_id then
              truthy(rawequal(old, after.submissions[rid]), "a settle changed another record " .. rid)
            end
          end
          eq(true, after.submissions[settle.record_id].deleted, "the settled record is tombstoned")
        end,
      })
    end)
  end)
end)
