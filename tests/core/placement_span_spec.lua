-- core/placement_span: the span placement reads against, the one rule for what each item needs on it, and
-- the reads a document's items need (AD-1, FR-022, FR-024, FR-025). Every law goes through the exports: the
-- key constructor and the plan builder are private.

local placement_span = require("lookout.core.placement_span")
local review_doc = require("lookout.core.review_doc")
local fx = require("core.support.review_doc")

local BASE, HEAD, PR_BASE = ("1"):rep(40), ("2"):rep(40), ("3"):rep(40)
local C, C2 = ("c"):rep(40), ("d"):rep(40)
---A commit no object need can be built from.
local BAD = "not-a-sha"

local SPANS = {
  pr = { kind = "pr", base = BASE, head = HEAD, pr = { number = 7, base_oid = PR_BASE } },
  commits = { kind = "commits", base = BASE, head = HEAD },
  worktree = { kind = "worktree", base = BASE, root = "/repo" },
}

-- Items ---------------------------------------------------------------------------------------------------

local function draft(id, side, commit, path)
  local d = fx.line_draft(id, path)
  d.side, d.commit = side, commit
  return d
end

---A lines note written at `commit`, or on the working tree when nil.
local function note(id, commit, path)
  local n = fx.lines_note(id, path)
  n.rev = commit and { kind = "commit", sha = commit } or { kind = "worktree" }
  return n
end

---A document of `drafts` and `notes`, those whose id is in `gone` deleted again.
local function doc_of(drafts, notes, gone)
  local puts, deletes = {}, {}
  local function add(kind, items)
    for _, item in ipairs(items) do
      puts[#puts + 1] = { kind = "put_" .. kind, [kind] = item }
      if gone and gone[item.id] then
        deletes[#deletes + 1] = { kind = "delete_" .. kind, id = item.id }
      end
    end
  end
  add("draft", drafts)
  add("note", notes)
  local doc = review_doc.apply(review_doc.empty(fx.KEY), puts, { now = 1, rev_ids = fx.fresh_revs("r", #puts) })
  return review_doc.apply(doc, deletes, { now = 2, rev_ids = fx.fresh_revs("r", #deletes) })
end

local function pick(rand, list)
  return list[rand(1, #list)]
end

---One span of any kind, and a document over few commits and paths, so items often share a key; some items
---are deleted.
local function gen_case(rand)
  local drafts, notes, gone = {}, {}, {}
  for i = 1, rand(0, 6) do
    local side, commit = pick(rand, { "LEFT", "RIGHT" }), pick(rand, { HEAD, C, C2, BAD })
    drafts[i] = rand(1, 5) == 1 and fx.file_draft("d" .. i) or draft("d" .. i, side, commit, pick(rand, { "a.lua", "b.lua" }))
    gone["d" .. i] = rand(1, 5) == 1 or nil
  end
  for i = 1, rand(0, 6) do
    local commit = pick(rand, { HEAD, C, C2, BAD, false }) or nil
    notes[i] = rand(1, 5) == 1 and fx.file_note("n" .. i) or note("n" .. i, commit, pick(rand, { "a.lua", "b.lua" }))
    gone["n" .. i] = rand(1, 5) == 1 or nil
  end
  return { span = SPANS[pick(rand, { "pr", "commits", "worktree" })], doc = doc_of(drafts, notes, gone) }
end

---The live drafts and notes of `doc`.
local function live(doc)
  local out = {}
  for _, section in ipairs({ doc.drafts, doc.notes }) do
    for _, item in pairs(section) do
      out[#out + 1] = item.value
    end
  end
  return out
end

---A key as one word, for a testcase's own lookups.
local function word(key)
  return key.side .. " " .. key.commit .. " " .. key.path
end

-- of ------------------------------------------------------------------------------------------------------

describe("placement_span.of", function()
  local PR = { number = 7, base_oid = PR_BASE, title = "a PR", head_oid = HEAD }
  local NEED = { kind = "pr", pr = 7 } -- the review span's own need, which a PlacementSpan does not carry

  it("answers a pr span with the PR's number and base, a commits span without a PR, a worktree span on a root", function()
    local headed, rooted = { need = NEED, base = BASE, head = HEAD }, { need = NEED, base = BASE, root = "/repo" }
    eq({ ok = true, value = SPANS.pr }, placement_span.of(headed, PR))
    eq({ ok = true, value = SPANS.commits }, placement_span.of(headed, nil))
    eq({ ok = true, value = SPANS.worktree }, placement_span.of(rooted, nil))
  end)

  it("refuses a review span with neither a head nor a root, or with both, whatever its PR", function()
    for _, span in ipairs({ { need = NEED, base = BASE }, { need = NEED, base = BASE, head = HEAD, root = "/repo" } }) do
      for _, pr in ipairs({ PR, false }) do
        local r = placement_span.of(span, pr or nil)
        eq({ false, "local_failed", "placements.span" }, { r.ok, r.error.kind, r.error.op })
        truthy(r.error.detail ~= "", "says why")
      end
    end
  end)

  it("the module exports of, need_for and reads_needed, and nothing that builds a key or a plan", function()
    local names = vim.tbl_keys(placement_span)
    table.sort(names)
    eq({ "need_for", "of", "reads_needed" }, names)
  end)
end)

-- need_for ------------------------------------------------------------------------------------------------

describe("placement_span.need_for", function()
  it("on a span with a head: file, head on either side, the working-tree note, a key for any other line item", function()
    for _, kind in ipairs({ "pr", "commits" }) do
      local function need(item)
        return placement_span.need_for(SPANS[kind], item)
      end
      eq({ kind = "file" }, need(fx.file_draft("d")))
      eq({ kind = "file" }, need(fx.file_note("n")))
      eq({ kind = "head" }, need(draft("d", "LEFT", HEAD)))
      eq({ kind = "head" }, need(draft("d", "RIGHT", HEAD)))
      eq({ kind = "head" }, need(note("n", HEAD)))
      eq({ kind = "worktree_note" }, need(note("n", nil)))
      eq({ kind = "keyed", key = { side = "LEFT", commit = C, path = "a.lua" } }, need(draft("d", "LEFT", C, "a.lua")))
      eq({ kind = "keyed", key = { side = "RIGHT", commit = C, path = "a.lua" } }, need(note("n", C, "a.lua")))
    end
  end)

  it("on a worktree span: file items and working-tree notes only; every other line item is unplaceable", function()
    local function need(item)
      return placement_span.need_for(SPANS.worktree, item).kind
    end
    eq({ "file", "file", "worktree_note" }, { need(fx.file_draft("d")), need(fx.file_note("n")), need(note("n", nil)) })
    for _, item in ipairs({ draft("d", "LEFT", C), draft("d", "RIGHT", HEAD), fx.range_draft("d"), fx.suggestion("d"), note("n", C) }) do
      eq("unplaceable", need(item))
    end
  end)

  it("property: every item has a need its span kind allows, and a key is the item's side, commit and path", function()
    property(gen_case, function(c)
      local allowed = c.span.kind == "worktree" and { "file", "worktree_note", "unplaceable" }
        or { "file", "worktree_note", "head", "keyed" }
      for _, item in ipairs(live(c.doc)) do
        local need = placement_span.need_for(c.span, item)
        truthy(vim.tbl_contains(allowed, need.kind), need.kind)
        eq(item.kind == "file", need.kind == "file")
        if need.kind == "keyed" then
          eq({ side = item.side or "RIGHT", commit = item.commit or item.rev.sha, path = item.path }, need.key)
        end
      end
    end)
  end)
end)

-- reads_needed --------------------------------------------------------------------------------------------

describe("placement_span.reads_needed", function()
  local LEFT, RIGHT = { side = "LEFT", commit = C, path = "a.lua" }, { side = "RIGHT", commit = C, path = "a.lua" }
  local both = doc_of({ draft("d1", "LEFT", C, "a.lua"), draft("d2", "RIGHT", C, "a.lua") }, {})

  it("on a pr span: a LEFT key from the merge base to the span's base, a RIGHT key to its head, with the PR's need", function()
    local need = { kind = "pr_oids", pr = 7, oids = { C } }
    eq({
      { kind = "merge_base", key = LEFT, base_oid = PR_BASE, to = BASE, head = HEAD, need = need },
      { kind = "show", key = RIGHT, to = HEAD, need = need },
    }, placement_span.reads_needed(SPANS.pr, both))
  end)

  it("on a commits span: a RIGHT key to its head with both commits' need; a LEFT key refused, having no PR base", function()
    local no_base = { kind = "local_failed", op = "review.drift", detail = "a LEFT-side line at " .. C .. " has no PR base" }
    eq({
      { kind = "refused", key = LEFT, error = no_base },
      { kind = "show", key = RIGHT, to = HEAD, need = { kind = "oids", oids = { C, HEAD } } },
    }, placement_span.reads_needed(SPANS.commits, both))
  end)

  it("refuses a key whose object need cannot be built, with that need's error", function()
    for _, kind in ipairs({ "pr", "commits" }) do
      local plans = placement_span.reads_needed(SPANS[kind], doc_of({}, { note("n", BAD) }))
      eq({ 1, "refused", "local_failed", "object_need" }, { #plans, plans[1].kind, plans[1].error.kind, plans[1].error.op })
    end
  end)

  it("lists plans in document order: drafts by id, then notes by id, each key where it is first needed", function()
    local doc = doc_of({ draft("d2", "RIGHT", C, "b.lua"), draft("d1", "RIGHT", C2, "a.lua") }, {
      note("n1", C, "b.lua"),
      note("n2", C, "a.lua"),
    })
    eq({ C2 .. " a.lua", C .. " b.lua", C .. " a.lua" }, vim.tbl_map(function(p)
      return p.key.commit .. " " .. p.key.path
    end, placement_span.reads_needed(SPANS.pr, doc)))
  end)

  it("property: one plan per distinct key of the live items, none for another, none on a worktree span", function()
    property(gen_case, function(c)
      local wanted, planned = {}, {}
      for _, item in ipairs(live(c.doc)) do
        local need = placement_span.need_for(c.span, item)
        if need.kind == "keyed" then
          wanted[word(need.key)] = true
        end
      end
      for _, p in ipairs(placement_span.reads_needed(c.span, c.doc)) do
        truthy(not planned[word(p.key)], "planned twice: " .. word(p.key))
        planned[word(p.key)] = true
      end
      eq(wanted, planned)
      truthy(c.span.kind ~= "worktree" or vim.tbl_isempty(planned), "nothing is read on a worktree span")
    end)
  end)

  it("property: a merge base is read only for a LEFT key of a pr span, which refuses only an unbuildable need", function()
    property(gen_case, function(c)
      for _, p in ipairs(placement_span.reads_needed(c.span, c.doc)) do
        local expected = p.key.side == "RIGHT" and "show" or c.span.kind == "pr" and "merge_base" or "refused"
        eq(p.key.commit == BAD and "refused" or expected, p.kind)
      end
    end)
  end)

  it("property: planning changes neither the span nor the document", function()
    property(gen_case, function(c)
      local before = vim.deepcopy(c)
      placement_span.reads_needed(c.span, c.doc)
      eq(before, c)
    end)
  end)
end)
