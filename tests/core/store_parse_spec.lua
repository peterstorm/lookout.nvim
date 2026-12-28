-- core/store_parse: the trust boundary for stored files (AD-26). Decoded JSON enters as `any` and
-- leaves as typed values: every item of every section parsed into its section's value (Draft and Note
-- per kind, Viewed, RefusedReply, SubmissionRecord), a bad item dropped and reported as
-- {section, id, reason}, a malformed or second live submission record making the whole file
-- unparseable, and nothing raised whatever it is given.

local store_parse = require("lookout.core.store_parse")
local review_doc = require("lookout.core.review_doc")
local submit = require("lookout.core.submit")
local sha256 = require("lookout.core.sha256")

local fx = require("core.support.review_doc")
local SHA, SHA2, KEY, SECTIONS = fx.SHA, fx.SHA2, fx.KEY, fx.SECTIONS
local file_draft, line_draft, range_draft, suggestion = fx.file_draft, fx.line_draft, fx.range_draft, fx.suggestion
local file_note, lines_note, refused = fx.file_note, fx.lines_note, fx.refused

---A submission record sent with draft d1 at rev r-d1; `overrides` replaces any field.
local function record(id, overrides)
  return fx.record(id, { d1 = "r-d1" }, overrides)
end

-- Builders: stored items as a peer session writes them ------------------------------------------------

local function live(value, rev)
  return { rev = rev or ("r-" .. (value.id or value.path)), at = 100, deleted = false, value = value }
end

local function tomb(rev)
  return { rev = rev or "r-gone", prev_rev = "r-before", at = 200, deleted = true }
end

---A stored file holding one live item of every section and kind, plus a tombstone per section. Every
---table in it is fresh (the key a copy), so a property that mutates the file in place cannot reach KEY.
local function full_file()
  return {
    schema = 1,
    key = vim.deepcopy(KEY),
    drafts = {
      d1 = live(file_draft("d1"), "r-d1"),
      d2 = live(line_draft("d2")),
      d3 = live(range_draft("d3")),
      d4 = live(suggestion("d4")),
      d5 = tomb(),
    },
    viewed = { ["src/a.lua"] = live({ path = "src/a.lua", blob = SHA }), ["src/gone.lua"] = tomb() },
    notes = { n1 = live(file_note("n1")), n2 = live(lines_note("n2")), n3 = tomb() },
    refused = { PRRT_1 = live(refused("PRRT_1")), PRRT_2 = tomb() },
    submissions = { s1 = live(record("s1")), s0 = tomb() },
  }
end

local function with(base, path, value)
  local out = vim.deepcopy(base)
  local t = out
  for i = 1, #path - 1 do
    t = t[path[i]]
  end
  t[path[#path]] = value
  return out
end

local function parse_ok(decoded)
  local r = store_parse.parse_review_doc(decoded)
  truthy(r.ok, "expected a parsed document, got " .. vim.inspect(r.error))
  return r.value
end

local function parse_err(decoded)
  local r = store_parse.parse_review_doc(decoded)
  truthy(not r.ok, "expected the file to be unparseable, got " .. vim.inspect(r.value))
  eq("local_failed", r.error.kind)
  eq("store.load", r.error.op)
  truthy(type(r.error.detail) == "string" and r.error.detail ~= "", "the error names why")
  return r.error
end

---The one dropped entry of a parse whose file differs from a well-formed one by one item.
local function only_drop(decoded, section, id)
  local parsed = parse_ok(decoded)
  eq(1, #parsed.dropped, "exactly one item dropped: " .. vim.inspect(parsed.dropped))
  local d = parsed.dropped[1]
  eq({ "item", section, id }, { d.kind, d.section, d.id })
  truthy(type(d.reason) == "string" and d.reason ~= "", "the drop names a reason")
  eq(nil, parsed.doc[section][id], "the dropped item is left out")
  return parsed, d
end

---A parsed document is well formed (support/review_doc's check) and holds at most one live submission
---record (a second one makes the file unparseable).
local function assert_well_formed(doc)
  fx.assert_well_formed(doc)
  local live_records = vim.tbl_filter(function(item)
    return not item.deleted
  end, vim.tbl_values(doc.submissions))
  truthy(#live_records <= 1, "at most one live submission record")
end

-- Goldens --------------------------------------------------------------------------------------------------

describe("parse_review_doc on a well-formed file", function()
  it("parses every section and kind into typed values and drops nothing", function()
    local file = full_file()
    local parsed = parse_ok(file)
    eq("current", parsed.kind)
    eq({}, parsed.dropped)
    eq(file, parsed.doc)
  end)

  it("reads absent sections as empty", function()
    local parsed = parse_ok({ schema = 1, key = { kind = "commit", sha = SHA } })
    eq(review_doc.empty({ kind = "commit", sha = SHA }), parsed.doc)
    eq({}, parsed.dropped)
  end)

  it("keeps only the declared fields of items and values", function()
    local file = full_file()
    file.drafts.d1.extra = "from a later lookout"
    file.drafts.d1.value.extra = true
    file.refused.PRRT_1.value.thread_id = "PRRT_1"
    file.refused.PRRT_1.value.action = "reply"
    eq(full_file(), parse_ok(file).doc)
  end)

  it("answers SHAs lowercase", function()
    local upper = string.rep("A", 40)
    local file = with(full_file(), { "drafts", "d1", "value", "commit" }, upper)
    eq(SHA, parse_ok(file).doc.drafts.d1.value.commit)
  end)

  it("keeps prev_rev when stored and leaves it nil on an item's first write", function()
    local doc = parse_ok(full_file()).doc
    eq("r-before", doc.drafts.d5.prev_rev)
    eq(nil, doc.drafts.d1.prev_rev)
  end)

  it("keeps older_revs when stored; a list that names no revs, or stands without a prev_rev, drops the item", function()
    local stored = with(full_file(), { "drafts", "d5", "older_revs" }, { "r-2", "r-1" })
    eq({ "r-2", "r-1" }, parse_ok(stored).doc.drafts.d5.older_revs)
    eq(nil, parse_ok(full_file()).doc.drafts.d5.older_revs, "a file from before older_revs")
    local _, d = only_drop(with(full_file(), { "drafts", "d5", "older_revs" }, { "r-2", 5 }), "drafts", "d5")
    eq("older_revs is not a list of revs", d.reason)
    _, d = only_drop(with(full_file(), { "drafts", "d1", "older_revs" }, { "r-1" }), "drafts", "d1")
    eq("older_revs without a prev_rev", d.reason)
  end)

  it("reads each review key kind", function()
    local name = "feat/auth"
    local hash8 = sha256.hex(name):sub(1, 8)
    for _, key in ipairs({
      { kind = "pr", n = 142 },
      { kind = "commit", sha = SHA2 },
      { kind = "branch", name = name, hash8 = hash8 },
      { kind = "since", branch = name, hash8 = hash8, from = SHA },
    }) do
      eq(key, parse_ok({ schema = 1, key = key }).doc.key)
    end
  end)

  it("reads a file of a newer schema with schema-1 rules", function()
    local file = full_file()
    file.schema = 2
    file.later_section = { x = 1 }
    file.drafts.bad = live(vim.tbl_extend("force", file_draft("bad"), { commit = "nope" }))
    local parsed = parse_ok(file)
    eq("newer", parsed.kind)
    eq(2, parsed.schema)
    eq(full_file(), parsed.doc)
    eq({ { kind = "item", section = "drafts", id = "bad", reason = "commit is not a SHA" } }, parsed.dropped)
  end)

  it("never changes the value it is given", function()
    local file = full_file()
    file.drafts.d1.value.commit = string.rep("A", 40)
    local before = vim.deepcopy(file)
    store_parse.parse_review_doc(file)
    eq(before, file)
  end)
end)

-- Unparseable files --------------------------------------------------------------------------------------------

describe("parse_review_doc on a file that is no review document", function()
  it("refuses a value that is not an object", function()
    for _, v in ipairs({ "text", 12, true, function() end }) do
      parse_err(v)
    end
    parse_err(nil)
  end)

  it("refuses a file without an integer schema of at least 1", function()
    for _, schema in ipairs({ "1", 0, -1, 1.5, true }) do
      parse_err(with(full_file(), { "schema" }, schema))
    end
    parse_err(with(full_file(), { "schema" }, nil))
  end)

  it("refuses a file whose key is no review key", function()
    for _, key in ipairs({
      "pr-7",
      { kind = "pr", n = "7" },
      { kind = "pr", n = 0 },
      { kind = "commit", sha = "abc" },
      { kind = "branch", name = "main", hash8 = "00000000" },
      { kind = "branch", name = "", hash8 = sha256.hex(""):sub(1, 8) },
      { kind = "since", branch = "main", hash8 = sha256.hex("main"):sub(1, 8), from = "HEAD" },
      { kind = "tag", name = "v1" },
    }) do
      parse_err(with(full_file(), { "key" }, key))
    end
    parse_err(with(full_file(), { "key" }, nil))
  end)
end)

-- Dropped items ----------------------------------------------------------------------------------------------

describe("parse_review_doc drops a bad item and keeps the rest", function()
  it("drops a draft whose commit is not a SHA, naming section, id and reason", function()
    local file = full_file()
    file.drafts.bad = live(vim.tbl_extend("force", line_draft("bad"), { commit = "not-a-sha" }))
    local parsed, d = only_drop(file, "drafts", "bad")
    eq("commit is not a SHA", d.reason)
    eq(full_file(), parsed.doc)
  end)

  it("drops a live item whose key is not review_doc.key_of of its value", function()
    only_drop(with(full_file(), { "drafts", "other" }, live(file_draft("d9"))), "drafts", "other")
    only_drop(with(full_file(), { "viewed", "src/b.lua" }, live({ path = "src/c.lua", blob = SHA })), "viewed", "src/b.lua")
    only_drop(with(full_file(), { "refused", "PRRT_9" }, live(refused("PRRT_8"))), "refused", "PRRT_9")
  end)

  it("drops an item whose value breaks its section's type", function()
    local cases = {
      { "drafts", "x", vim.tbl_extend("force", file_draft("x"), { path = "../etc/passwd" }) },
      { "drafts", "x", vim.tbl_extend("force", file_draft("x"), { path = "/abs" }) },
      { "drafts", "x", vim.tbl_extend("force", file_draft("x"), { side = "MIDDLE" }) },
      { "drafts", "x", vim.tbl_extend("force", file_draft("x"), { body = 3 }) },
      { "drafts", "x", vim.tbl_extend("force", file_draft("x"), { kind = "comment" }) },
      { "drafts", "x", vim.tbl_extend("force", line_draft("x"), { line = 0 }) },
      { "drafts", "x", vim.tbl_extend("force", line_draft("x"), { line = 2.5 }) },
      { "drafts", "x", vim.tbl_extend("force", line_draft("x"), { snapshot = { 1 } }) },
      { "drafts", "x", vim.tbl_extend("force", line_draft("x"), { snapshot = { "a\nb" } }) },
      { "drafts", "x", vim.tbl_extend("force", suggestion("x"), { replacement = "new" }) },
      { "viewed", "src/a.lua", { path = "src/a.lua", blob = "HEAD" } },
      { "notes", "x", vim.tbl_extend("force", file_note("x"), { rev = { kind = "commit", sha = "x" } }) },
      { "notes", "x", vim.tbl_extend("force", file_note("x"), { rev = { kind = "stash" } }) },
      { "notes", "x", vim.tbl_extend("force", file_note("x"), { kind = "line" }) },
      { "refused", "x", { id = "x", text = "t" } },
      { "refused", "x", { id = "x", text = "t", reason = false } },
      { "drafts", "", file_draft("") },
      { "drafts", "a\1b", file_draft("a\1b") },
    }
    for _, c in ipairs(cases) do
      local file = full_file()
      file[c[1]][c[2]] = live(c[3], "r-x")
      local parsed = parse_ok(file)
      eq(1, #parsed.dropped, c[1] .. " " .. vim.inspect(c[3]))
      eq(c[1], parsed.dropped[1].section)
    end
  end)

  -- T24's deferred advisory: the line-draft invariants are parsed, not trusted.
  it("drops a line draft whose snapshot is not exactly one line", function()
    for _, snapshot in ipairs({ {}, { "a", "b" } }) do
      only_drop(with(full_file(), { "drafts", "x" }, live(vim.tbl_extend("force", line_draft("x"), { snapshot = snapshot }))), "drafts", "x")
    end
  end)

  it("drops a range draft whose range is one line or inverted", function()
    local one = vim.tbl_extend("force", range_draft("x"), { range = { first = 4, last = 4 }, snapshot = { "a" } })
    local _, d = only_drop(with(full_file(), { "drafts", "x" }, live(one)), "drafts", "x")
    eq("range is not two or more lines", d.reason)
    local inverted = vim.tbl_extend("force", range_draft("x"), { range = { first = 5, last = 3 } })
    only_drop(with(full_file(), { "drafts", "x" }, live(inverted)), "drafts", "x")
  end)

  it("drops a range draft, suggestion or lines note whose snapshot does not cover its range", function()
    local cases = {
      { "drafts", vim.tbl_extend("force", range_draft("x"), { snapshot = { "a", "b" } }) },
      { "drafts", vim.tbl_extend("force", range_draft("x"), { snapshot = { "a", "b", "c", "d" } }) },
      { "drafts", vim.tbl_extend("force", suggestion("x"), { snapshot = {} }) },
      { "drafts", vim.tbl_extend("force", suggestion("x"), { range = { first = 9, last = 10 } }) },
      { "notes", vim.tbl_extend("force", lines_note("x"), { snapshot = { "one" } }) },
    }
    for _, c in ipairs(cases) do
      local _, d = only_drop(with(full_file(), { c[1], "x" }, live(c[2])), c[1], "x")
      eq("snapshot does not cover range", d.reason)
    end
  end)

  it("keeps a single-line suggestion, one spanning lines, and one proposing no lines", function()
    local single = vim.tbl_extend("force", suggestion("x"), { range = { first = 6, last = 6 }, snapshot = { "only" }, replacement = { "first", "second" } })
    local multi = vim.tbl_extend("force", suggestion("x"), { range = { first = 2, last = 3 }, snapshot = { "p", "q" }, replacement = { "r" } })
    local empty = vim.tbl_extend("force", suggestion("x"), { range = { first = 2, last = 3 }, snapshot = { "p", "q" }, replacement = {} })
    for _, value in ipairs({ single, multi, empty }) do
      local parsed = parse_ok(with(full_file(), { "drafts", "x" }, live(value)))
      eq({}, parsed.dropped, vim.inspect(value))
      eq(value, parsed.doc.drafts.x.value)
    end
    eq(single.range.first, single.range.last, "the single-line case covers exactly one line")
    eq(1, #single.snapshot)
  end)

  it("drops a suggestion that is not on RIGHT", function()
    local left = vim.tbl_extend("force", suggestion("x"), { side = "LEFT" })
    local _, d = only_drop(with(full_file(), { "drafts", "x" }, live(left)), "drafts", "x")
    eq("side of a suggestion is not RIGHT", d.reason)
  end)

  it("drops an item whose stamp is malformed", function()
    local base = live(file_draft("x"), "r-x")
    for _, item in ipairs({
      with(base, { "rev" }, nil),
      with(base, { "rev" }, 5),
      with(base, { "prev_rev" }, 5),
      with(base, { "at" }, "now"),
      with(base, { "at" }, 1.5),
      with(base, { "deleted" }, nil),
      with(base, { "deleted" }, "false"),
      with(base, { "value" }, nil),
      "an item",
    }) do
      only_drop(with(full_file(), { "drafts", "x" }, item), "drafts", "x")
    end
  end)

  it("reads a tombstone without a value and drops one that carries a value", function()
    local doc = parse_ok(full_file()).doc
    eq({ rev = "r-gone", prev_rev = "r-before", at = 200, deleted = true }, doc.notes.n3)
    local carrying = vim.tbl_extend("force", tomb(), { value = file_draft("x") })
    local _, d = only_drop(with(full_file(), { "drafts", "x" }, carrying), "drafts", "x")
    eq("a tombstone carries a value", d.reason)
  end)

  it("drops a tombstone whose key is not its section's key", function()
    only_drop(with(full_file(), { "viewed", "../up" }, tomb()), "viewed", "../up")
    only_drop(with(full_file(), { "drafts", "" }, tomb()), "drafts", "")
  end)

  it("drops a section that is not an object as a section drop, naming no item", function()
    local parsed = parse_ok(with(full_file(), { "notes" }, "notes"))
    eq({ { kind = "section", section = "notes", reason = "is not an object" } }, parsed.dropped)
    eq({}, parsed.doc.notes)
  end)

  it("describes an item drop by its id and a section drop as the whole section, in one line each", function()
    local item = { kind = "item", section = "drafts", id = "d1", reason = "commit is not a SHA" }
    local section = { kind = "section", section = "notes", reason = "is not an object" }
    eq("store /r.json dropped drafts d1: commit is not a SHA", store_parse.describe_dropped("/r.json", item))
    eq("store /r.json dropped the whole notes section: is not an object", store_parse.describe_dropped("/r.json", section))
  end)

  it("FR-100: warns of the drafts and notes a write erases, counted, naming the file; before and after the write", function()
    local function item(section, id)
      return { kind = "item", section = section, id = id, reason = "commit is not a SHA" }
    end
    local whole = { kind = "section", section = "notes", reason = "is not an object" }
    eq(
      "lookout: cannot read 1 draft and 2 notes in /r.json; the next write to that file erases what it cannot read, so copy the file first (:Lookout log says why)",
      store_parse.describe_unread("/r.json", { item("drafts", "a"), item("viewed", "x"), item("notes", "b"), item("notes", "c") }, false)
    )
    eq(
      "lookout: could not read 2 drafts and its whole notes section in /r.json; a write to that file just erased what it could not read (:Lookout log says why)",
      store_parse.describe_unread("/r.json", { item("drafts", "a"), item("drafts", "b"), whole }, true)
    )
    truthy(not store_parse.describe_unread("/a\27[31m\nb.json", { whole }, false):find("[%c]"), "one clean line")
  end)

  it("FR-051: warns of the unsent replies a write erases, counted or all of them, beside drafts and notes", function()
    local function item(section, id)
      return { kind = "item", section = section, id = id, reason = "body is not text" }
    end
    local function named(dropped)
      return store_parse.describe_unread("/r.json", dropped, false):match("cannot read (.-) in /r%.json")
    end
    eq("1 unsent reply", named({ item("refused", "PRRT_1") }))
    eq("1 draft, 1 note and 2 unsent replies", named({ item("refused", "a"), item("refused", "b"), item("notes", "n"), item("drafts", "d") }))
    eq("all its unsent replies", named({ { kind = "section", section = "refused", reason = "is not an object" } }))
  end)

  it("warns of nothing when no draft or note was dropped", function()
    eq(nil, store_parse.describe_unread("/r.json", {}, false))
    eq(nil, store_parse.describe_unread("/r.json", { { kind = "item", section = "viewed", id = "x", reason = "no" } }, true))
  end)

  it("drops the items of a list-shaped section, naming each index", function()
    local parsed = parse_ok(with(full_file(), { "refused" }, { live(refused("PRRT_1")) }))
    eq(1, #parsed.dropped)
    eq("1", parsed.dropped[1].id)
    eq({}, parsed.doc.refused)
  end)

  it("reports a dropped id cleaned to one line", function()
    local parsed = parse_ok(with(full_file(), { "drafts", "bad\27[31m\nid" }, tomb()))
    eq(1, #parsed.dropped)
    eq("bad[31m id", parsed.dropped[1].id)
  end)

  it("reports drops in section order, then by id", function()
    local file = full_file()
    file.drafts.z = "z"
    file.drafts.a = "a"
    file.viewed.b = "b"
    local parsed = parse_ok(file)
    eq({ "drafts:a", "drafts:z", "viewed:b" }, vim.tbl_map(function(d)
      return d.section .. ":" .. d.id
    end, parsed.dropped))
  end)
end)

-- Submission records (AD-5) ------------------------------------------------------------------------------------

describe("parse_review_doc on submission records", function()
  it("reads a live record and tombstones", function()
    local doc = parse_ok(full_file()).doc
    eq(record("s1"), doc.submissions.s1.value)
    eq(true, doc.submissions.s0.deleted)
  end)

  it("reads a record stored before the typed body was, as typed whole", function()
    local old = record("s1", nil, { body = "Two blockers.\n\nsrc/a.lua:4\nwhy?" })
    old.typed = nil
    local doc = parse_ok(with(full_file(), { "submissions", "s1", "value" }, old)).doc
    eq({ old.body, old.body }, { doc.submissions.s1.value.typed, doc.submissions.s1.value.body })
  end)

  it("reads the comments a record holds; one stored before records held them has none", function()
    local comments = { { path = "src/a.lua", body = "why?\n" }, { path = "src/b.lua", body = "" } }
    for _, held in ipairs({ comments, {}, "none" }) do
      local r = record("s1", { comments = held ~= "none" and held or nil })
      local doc = parse_ok(with(full_file(), { "submissions", "s1", "value" }, r)).doc
      eq(held ~= "none" and held or nil, doc.submissions.s1.value.comments)
    end
  end)

  it("refuses the whole file when a record is malformed rather than dropping it", function()
    for _, overrides in ipairs({
      { typed = false },
      { commit = "abc" },
      { login = "" },
      { login = "has space" },
      { pr = 0 },
      { pr = "7" },
      { body = false },
      { inline_count = -1 },
      { inline_count = 1.5 },
      { comments = "two" },
      { comments = { { path = "../up", body = "x" } } },
      { comments = { { path = "src/a.lua" } } },
      { draft_revs = "d1" },
      { draft_revs = { d1 = 3 } },
      { draft_revs = { [""] = "r" } },
      { fingerprint = "short" },
      { fingerprint = string.rep("g", 64) },
      { started_at = "then" },
      { settle_until = 1000 },
      { settle_until = 999 },
      { id = "other" },
    }) do
      parse_err(with(full_file(), { "submissions", "s1", "value" }, record("s1", overrides)))
    end
    parse_err(with(full_file(), { "submissions", "s1", "rev" }, nil))
    parse_err(with(full_file(), { "submissions", "s0", "value" }, record("s0")))
    parse_err(with(full_file(), { "submissions" }, "records"))
  end)

  it("refuses a record whose event is not one of GitHub's three", function()
    for _, event in ipairs({ "comment", "MERGE", "", 1 }) do
      parse_err(with(full_file(), { "submissions", "s1", "value", "event" }, event))
    end
    for _, event in ipairs(submit.EVENTS) do
      eq(event, parse_ok(with(full_file(), { "submissions", "s1", "value", "event" }, event)).doc.submissions.s1.value.event)
    end
  end)

  -- That a caller editing review_event.list()'s answer widens nothing is review_event_spec's to pin.
  it("checks a record's event against core/review_event, not submit.EVENTS: widening that list widens nothing", function()
    local patch = require("support.patch")
    local widened = vim.list_extend(vim.deepcopy(submit.EVENTS), { "DISMISS" })
    local r = patch.with_patched(patch.list_contents(submit.EVENTS, widened), function()
      return store_parse.parse_review_doc(with(full_file(), { "submissions", "s1", "value", "event" }, "DISMISS"))
    end)
    eq(false, r.ok)
    truthy(r.error.detail:find("review event", 1, true), "refused for its event: " .. r.error.detail)
  end)

  it("refuses a file holding two live records", function()
    local err = parse_err(with(full_file(), { "submissions", "s2" }, live(record("s2"))))
    truthy(err.detail:find("two", 1, true), "the detail names two live records: " .. err.detail)
  end)

  it("reads a file with no live record", function()
    local parsed = parse_ok(with(full_file(), { "submissions", "s1" }, tomb()))
    eq({}, parsed.dropped)
  end)
end)

-- Properties ------------------------------------------------------------------------------------------------------

---A random JSON-ish value: nil, booleans, numbers (NaN and inf included), strings, lists and objects.
local function gen_any(rand, depth)
  local pick = rand(depth > 2 and 6 or 8)
  if pick == 1 then
    return nil
  elseif pick == 2 then
    return rand(2) == 1
  elseif pick == 3 then
    -- the large one has 14 digits: all that Neovim 0.10's vim.json.encode writes
    return ({ 0, -1, 1.5, 99999999999999, 0 / 0, math.huge, rand(100) })[rand(7)]
  elseif pick == 4 then
    return ({ "", "x", "a\0b", "../x", "RIGHT", "COMMENT", SHA, "r-1", "\27[2J" })[rand(9)]
  elseif pick == 5 then
    return ({ "file", "line", "range", "suggestion", "lines", "commit", "worktree" })[rand(7)]
  elseif pick == 6 then
    return function() end
  elseif pick == 7 then
    local t = {}
    for i = 1, rand(0, 3) do
      t[i] = gen_any(rand, depth + 1)
    end
    return t
  end
  local t = {}
  local keys = { "kind", "id", "path", "value", "rev", "at", "deleted", "range", "snapshot", "first", "last", "schema", "key", "drafts" }
  for _ = 1, rand(0, 4) do
    t[keys[rand(#keys)]] = gen_any(rand, depth + 1)
  end
  return t
end

---Every table inside `v`, with a path to it.
local function tables_in(v, out, path)
  out = out or {}
  path = path or {}
  if type(v) == "table" then
    out[#out + 1] = { t = v, path = path }
    for k, child in pairs(v) do
      local p = vim.list_extend({}, path)
      p[#p + 1] = k
      tables_in(child, out, p)
    end
  end
  return out
end

---A well-formed file with a few random edits deep inside it.
local function gen_mutated(rand)
  local file = full_file()
  for _ = 1, rand(1, 4) do
    local all = tables_in(file)
    local target = all[rand(#all)].t
    local keys = vim.tbl_keys(target)
    local k = #keys > 0 and rand(3) > 1 and keys[rand(#keys)] or ({ "kind", "value", "x", 1 })[rand(4)]
    target[k] = gen_any(rand, 1)
  end
  return file
end

describe("parse_review_doc properties", function()
  it("never raises and answers a well-formed document on any input", function()
    property(function(rand)
      return rand(2) == 1 and gen_any(rand, 0) or gen_mutated(rand)
    end, function(input)
      local ok, r = pcall(store_parse.parse_review_doc, input)
      truthy(ok, "raised: " .. tostring(r))
      truthy(type(r) == "table" and type(r.ok) == "boolean", "a Result")
      if r.ok then
        assert_well_formed(r.value.doc)
      else
        eq("local_failed", r.error.kind)
        eq("store.load", r.error.op)
      end
    end)
  end)

  it("re-reading what it answered drops nothing and answers the same document", function()
    property(gen_mutated, function(input)
      local r = store_parse.parse_review_doc(input)
      if r.ok then
        local again = parse_ok(r.value.doc)
        eq({}, again.dropped)
        eq(r.value.doc, again.doc)
      end
    end)
  end)

  it("a document survives a JSON round trip unchanged", function()
    property(gen_mutated, function(input)
      local r = store_parse.parse_review_doc(input)
      if r.ok then
        local decoded = vim.json.decode(vim.json.encode(r.value.doc), { luanil = { object = true, array = true } })
        eq(r.value.doc, parse_ok(decoded).doc)
      end
    end)
  end)

  it("never changes its input", function()
    ---Deep equality that holds NaN equal to NaN (the generator stores NaN).
    local function same(a, b)
      if a ~= a and b ~= b then
        return true
      elseif type(a) ~= "table" or type(b) ~= "table" then
        return a == b
      end
      for k, v in pairs(a) do
        if not same(v, b[k]) then
          return false
        end
      end
      for k in pairs(b) do
        if a[k] == nil then
          return false
        end
      end
      return true
    end
    property(gen_mutated, function(input)
      local before = vim.deepcopy(input)
      store_parse.parse_review_doc(input)
      truthy(same(before, input), "the input changed")
    end)
  end)
end)

-- A writer's saved revs (NFR-023) --------------------------------------------------------------------------------

---What a saved-revs file read as `decoded` holds, with every section present.
local function saved_revs(sections)
  local out = {}
  for _, section in ipairs(SECTIONS) do
    out[section] = (sections or {})[section] or {}
  end
  return out
end

---`dropped` in a stable order: pairs decides the order of a section's item drops.
local function sorted_drops(dropped)
  local out = vim.deepcopy(dropped)
  table.sort(out, function(a, b)
    return (a.section .. "\0" .. (a.id or "")) < (b.section .. "\0" .. (b.id or ""))
  end)
  return out
end

describe("parse_saved", function()
  it("reads each section's string id -> string rev entries and drops nothing", function()
    local file = { drafts = { d1 = "r1", d2 = "r2" }, viewed = { ["src/a.lua"] = "rv" }, submissions = { s = "rs" } }
    local saved, dropped = store_parse.parse_saved(true, file)
    eq(saved_revs(file), saved)
    eq({}, dropped)
  end)

  it("reads no file, an empty table, as every section present and empty", function()
    local saved, dropped = store_parse.parse_saved(true, {})
    eq(saved_revs(), saved)
    eq({}, dropped)
  end)

  it("drops every section of bytes that are not JSON, each naming the decoder's error", function()
    local saved, dropped = store_parse.parse_saved(false, "Expected value but found invalid token at character 1")
    eq(saved_revs(), saved)
    eq(vim.tbl_map(function(section)
      return { kind = "section", section = section, reason = "is not JSON: Expected value but found invalid token at character 1" }
    end, SECTIONS), dropped)
  end)

  it("drops every section of JSON that is not an object of sections", function()
    for _, decoded in ipairs({ "revs", 42, true }) do
      local saved, dropped = store_parse.parse_saved(true, decoded)
      eq(saved_revs(), saved)
      eq(vim.tbl_map(function(section)
        return { kind = "section", section = section, reason = "is not a table of saved revs" }
      end, SECTIONS), dropped, vim.inspect(decoded))
    end
  end)

  it("drops a section that is not a table as a section drop, naming no item, and keeps the others", function()
    local saved, dropped = store_parse.parse_saved(true, { drafts = "r1", notes = { n = "rn" } })
    eq(saved_revs({ notes = { n = "rn" } }), saved)
    eq({ { kind = "section", section = "drafts", reason = "is not a table of saved revs" } }, dropped)
  end)

  it("drops an item whose rev is not a string or whose id is not a string, naming the id, and keeps the rest", function()
    local saved, dropped = store_parse.parse_saved(true, { drafts = { ok = "r1", bad = 42, [3] = "r3", gone = {} } })
    eq(saved_revs({ drafts = { ok = "r1" } }), saved)
    eq({
      { kind = "item", section = "drafts", id = "3", reason = "is not a saved rev" },
      { kind = "item", section = "drafts", id = "bad", reason = "is not a saved rev" },
      { kind = "item", section = "drafts", id = "gone", reason = "is not a saved rev" },
    }, sorted_drops(dropped))
  end)

  it("reports drops in section order", function()
    local _, dropped = store_parse.parse_saved(true, { submissions = 1, drafts = 2, refused = { x = 3 } })
    eq({ "drafts", "refused", "submissions" }, vim.tbl_map(function(d)
      return d.section
    end, dropped))
  end)

  it("ignores a key that is no section", function()
    local saved, dropped = store_parse.parse_saved(true, { drafts = { d = "r" }, comments = { c = "rc" }, schema = 1 })
    eq(saved_revs({ drafts = { d = "r" } }), saved)
    eq({}, dropped)
  end)
end)

describe("parse_saved properties", function()
  ---A saved-revs file with random corruption: a section, an id or a rev replaced by any JSON-ish value.
  local function gen_saved_file(rand)
    if rand(4) == 1 then
      return gen_any(rand, 0)
    end
    local file = {}
    for _, section in ipairs(SECTIONS) do
      if rand(5) > 1 then
        local revs = {}
        for i = 1, rand(0, 3) do
          revs["id" .. i] = "r" .. rand(9)
        end
        file[section] = revs
      end
    end
    for _ = 1, rand(0, 2) do
      local section = SECTIONS[rand(#SECTIONS)]
      if rand(2) == 1 or type(file[section]) ~= "table" then
        file[section] = gen_any(rand, 1)
      else
        file[section][rand(2) == 1 and "x" or rand(3)] = gen_any(rand, 1)
      end
    end
    return file
  end

  ---The number of entries in a table.
  local function size(t)
    return vim.tbl_count(type(t) == "table" and t or {})
  end

  it("never raises, answers every section as string -> string, and accounts for every stored entry", function()
    property(gen_saved_file, function(input)
      local before = vim.deepcopy(input)
      local ok, saved, dropped = pcall(store_parse.parse_saved, true, input)
      truthy(ok, "raised: " .. tostring(saved))
      eq(SECTIONS, vim.tbl_filter(function(s)
        return saved[s] ~= nil
      end, SECTIONS))
      eq(#SECTIONS, vim.tbl_count(saved), "only the review document's sections")
      local items = 0
      for _, section in ipairs(SECTIONS) do
        for id, rev in pairs(saved[section]) do
          truthy(type(id) == "string" and type(rev) == "string", section .. ": " .. vim.inspect({ id, rev }))
          eq(rev, input[section][id], "kept as stored")
        end
        items = items + size(saved[section])
      end
      local item_drops = #vim.tbl_filter(function(d)
        return d.kind == "item"
      end, dropped)
      local stored = 0
      for _, section in ipairs(SECTIONS) do
        stored = stored + (type(input) == "table" and size(input[section]) or 0)
      end
      eq(stored, items + item_drops, "every stored entry is kept or dropped")
      eq(vim.inspect(before), vim.inspect(input), "the input is unchanged")
    end)
  end)

  it("re-reading what it answered drops nothing and answers the same revs (idempotent)", function()
    property(gen_saved_file, function(input)
      local saved = store_parse.parse_saved(true, input)
      local again, dropped = store_parse.parse_saved(true, saved)
      eq(saved, again)
      eq({}, dropped)
    end)
  end)
end)

-- The commit-to-PR cache (FR-104) ------------------------------------------------------------------------------

local function pr_ref(n, state)
  return { number = n, title = "PR " .. n, author = { kind = "user", login = "alice" }, base_ref = "main", state = state or { kind = "open" } }
end

local function cache()
  return {
    schema = 1,
    entries = {
      [SHA] = { pr_ref(1), pr_ref(2, { kind = "merged", at = 1700000000 }) },
      [SHA2] = { vim.tbl_extend("force", pr_ref(3, { kind = "closed" }), { author = { kind = "unknown" } }) },
      [string.rep("d", 40)] = {},
    },
  }
end

describe("parse_commit_prs", function()
  it("parses every entry into PrRefs and drops nothing", function()
    local r = store_parse.parse_commit_prs(cache())
    truthy(r.ok, vim.inspect(r.error))
    eq(cache().entries, r.value.entries)
    eq({}, r.value.dropped)
  end)

  it("reads absent entries as empty", function()
    local r = store_parse.parse_commit_prs({ schema = 1 })
    eq({ entries = {}, dropped = {} }, r.value)
  end)

  it("drops a whole entry when one of its PRs is malformed, so no partial list is trusted", function()
    for _, bad in ipairs({
      with(pr_ref(9), { "number" }, 0),
      with(pr_ref(9), { "title" }, 4),
      with(pr_ref(9), { "author" }, { kind = "user", login = "" }),
      with(pr_ref(9), { "author" }, { kind = "bot" }),
      with(pr_ref(9), { "base_ref" }, ""),
      with(pr_ref(9), { "state" }, { kind = "merged" }),
      with(pr_ref(9), { "state" }, { kind = "draft" }),
      "a PR",
    }) do
      local file = cache()
      table.insert(file.entries[SHA], bad)
      local r = store_parse.parse_commit_prs(file)
      truthy(r.ok, vim.inspect(r.error))
      eq(nil, r.value.entries[SHA])
      eq(cache().entries[SHA2], r.value.entries[SHA2])
      eq(1, #r.value.dropped)
      eq({ "item", "entries", SHA }, { r.value.dropped[1].kind, r.value.dropped[1].section, r.value.dropped[1].id })
    end
  end)

  it("drops an entry whose key is not a lowercase SHA or whose value is no list", function()
    for _, key in ipairs({ "HEAD", string.rep("A", 40), "abc" }) do
      local file = with(cache(), { "entries", key }, { pr_ref(1) })
      local r = store_parse.parse_commit_prs(file)
      eq(1, #r.value.dropped)
      eq(nil, r.value.entries[key])
    end
    local r = store_parse.parse_commit_prs(with(cache(), { "entries", SHA }, { number = 1 }))
    eq(1, #r.value.dropped)
  end)

  it("answers titles sanitized and single-lined", function()
    local file = with(cache(), { "entries", SHA, 1, "title" }, "two\nlines\27[1m")
    eq("two lines[1m", store_parse.parse_commit_prs(file).value.entries[SHA][1].title)
  end)

  it("refuses a value that is no cache file of schema 1", function()
    for _, v in ipairs({ "x", 3, { entries = {} }, { schema = 2, entries = {} }, { schema = "1" } }) do
      local r = store_parse.parse_commit_prs(v)
      eq(false, r.ok)
      eq("local_failed", r.error.kind)
      eq("store.load", r.error.op)
    end
  end)

  it("drops entries that are not an object", function()
    local r = store_parse.parse_commit_prs({ schema = 1, entries = "x" })
    eq({ entries = {}, dropped = { { kind = "section", section = "entries", reason = "is not an object" } } }, r.value)
  end)

  it("never raises on any input", function()
    property(function(rand)
      local file = cache()
      if rand(2) == 1 then
        return gen_any(rand, 0)
      end
      local all = tables_in(file)
      for _ = 1, rand(1, 3) do
        local target = all[rand(#all)].t
        local keys = vim.tbl_keys(target)
        target[#keys > 0 and keys[rand(#keys)] or "x"] = gen_any(rand, 1)
      end
      return file
    end, function(input)
      local ok, r = pcall(store_parse.parse_commit_prs, input)
      truthy(ok, "raised: " .. tostring(r))
      truthy(type(r) == "table" and type(r.ok) == "boolean", "a Result")
    end)
  end)
end)

describe("the shared review-document fixtures (tests/core/support/review_doc.lua)", function()
  it("are values a session can write: store_parse keeps every one and drops nothing", function()
    local file = {
      schema = 1,
      key = KEY,
      drafts = {
        f = live(fx.file_draft("f", "a body")),
        l = live(fx.line_draft("l", "lib/x.lua", 7)),
        r = live(fx.range_draft("r", "lib/x.lua", 2, 6)),
        s1 = live(fx.suggestion("s1")),
        s2 = live(fx.suggestion("s2", "lib/y.lua", 3, 5)),
      },
      viewed = { ["src/a.lua"] = live(fx.viewed("src/a.lua")) },
      notes = { n = live(fx.file_note("n", "lib/z.lua", "a note")), m = live(fx.lines_note("m", "lib/z.lua", 4, 9)) },
      refused = { PRRT_1 = live(fx.refused("PRRT_1", "a reply")) },
      submissions = { s = live(fx.record("s", { f = "r-f" })) },
    }
    local parsed = parse_ok(file)
    eq({}, parsed.dropped)
    eq(file, parsed.doc)
    fx.assert_well_formed(parsed.doc)
  end)
end)
