-- orchestrator/placements (AD-1, LC-2; FR-021 to FR-023, FR-025, FR-026): one review tab's placements over
-- the shared fake ObjectStore. What the machine decides is tested in tests/core/placements_machine_spec.lua;
-- here, that each step's effects are performed: the reads as planned and only once, each answer in the span
-- its read was started for, every waiting call answered, the warnings said, and nothing for a closed tab.
--
-- A file's versions are told apart by the lines added above the fixtures' own: a draft on line 4 stands at
-- 4 + <lines added>, so the line it is placed on names the version its item drift was read to.

local machine = require("lookout.core.placements_machine")
local object_need = require("lookout.core.object_need")
local review_doc = require("lookout.core.review_doc")
local fake_objects = require("orchestrator.support.object_store")
local fx = require("core.support.review_doc")
local results = require("support.results")
local scan = require("support.source_scan")
require("support.world") -- setup, in the wiring case, runs over its stand-ins

local placements = require("lookout.orchestrator.placements")

local ok, err = results.ok, results.err
local WARN = vim.log.levels.WARN

local BASE, HEAD, HEAD2, PR_BASE = ("1"):rep(40), ("2"):rep(40), ("4"):rep(40), ("3"):rep(40)
local C, FORK = ("c"):rep(40), ("f"):rep(40)

local PR = { kind = "pr", base = BASE, head = HEAD, pr = { number = 7, base_oid = PR_BASE } }
local PR2 = { kind = "pr", base = BASE, head = HEAD2, pr = { number = 7, base_oid = PR_BASE } }
local COMMITS = { kind = "commits", base = BASE, head = HEAD }
local WORKTREE = { kind = "worktree", base = BASE, root = "/repo" }

---How many lines each version has above the fixtures' own. FORK is the merge base a LEFT line at C counts in.
local ADDED = { [C] = 0, [FORK] = 0, [BASE] = 1, [HEAD] = 2, [HEAD2] = 5 }

---Lines 1-6 as the fixtures' snapshots spell them, under `n` added ones.
local function file(n)
  local lines = {}
  for i = 1, n do
    lines[i] = "added " .. i
  end
  for i = 1, 6 do
    lines[n + i] = "line " .. i
  end
  return lines
end

local function show(rev)
  return ok(file(ADDED[rev]))
end

local function failure(why)
  return err({ kind = "local_failed", op = "show", detail = why })
end

---FR-021's line for `named` ("1 draft") on `path`, written at C, with its verb, and why.
local function warning(named, verb, path, why)
  return ("lookout: %s on %s written at ccccccc %s outdated, as how that file changed since could not be read (%s); R reads it again")
    :format(named, path, verb, why)
end

-- Items -----------------------------------------------------------------------------------------------------

---A line draft on line 4, written at `commit`.
local function draft(id, side, commit, path)
  local d = fx.line_draft(id, path or "a.lua")
  d.side, d.commit = side, commit
  return d
end

---A note on lines 1-2, written at `commit`, or on the working tree when nil.
local function note(id, commit, path)
  local n = fx.lines_note(id, path or "a.lua")
  n.rev = commit and { kind = "commit", sha = commit } or { kind = "worktree" }
  return n
end

local function put(doc, drafts, notes)
  local changes = {}
  for _, d in ipairs(drafts or {}) do
    changes[#changes + 1] = { kind = "put_draft", draft = d }
  end
  for _, n in ipairs(notes or {}) do
    changes[#changes + 1] = { kind = "put_note", note = n }
  end
  return review_doc.apply(doc, changes, { now = 1, rev_ids = fx.fresh_revs("p", #changes) })
end

local function doc_of(drafts, notes)
  return put(review_doc.empty(fx.KEY), drafts, notes)
end

---Where each item stands: { <id> = its first line | "outdated: <cause>" | "file" }.
local function where(p)
  local out = {}
  for _, list in ipairs({ p.drafts, p.notes }) do
    for _, item in ipairs(list) do
      local r = item.relocation
      out[(item.draft or item.note).id] = not r and "file" or r.range and r.range.first or ("outdated: " .. r.cause)
    end
  end
  return out
end

-- A tab ------------------------------------------------------------------------------------------------------

---A tab's Placements over a fake ObjectStore: `doc` is its document, `open` its token's answer, `content`
---the working-tree content it has, `said` what it was told to notify. `opts` are the fake's.
local function tab(doc, opts)
  local t = { doc = doc, open = true, content = {}, said = {} }
  t.objects = fake_objects.new(vim.tbl_extend("keep", opts or {}, { answers = { show = show, merge_base = ok(FORK), diff_files = ok({}) } }))
  t.p = placements.new({
    objects = t.objects,
    state = {
      loaded = function()
        return { doc = t.doc }
      end,
    },
    token = function()
      return t.open
    end,
    notify = function(msg, level)
      t.said[#t.said + 1] = { msg, level }
    end,
    content_of = function(path)
      return t.content[path]
    end,
  })
  ---Asks for the placements: the answers so far, each as `where` reads it.
  function t.ask()
    local got = {}
    t.p:placed(function(p)
      got[#got + 1] = where(p)
    end)
    return got
  end
  ---The files shown, in order, as "<the commit's first digit>:<path>".
  function t.shown()
    return vim.tbl_map(function(c)
      return c.args[1]:sub(1, 1) .. ":" .. c.args[2]
    end, t.objects.named("show"))
  end
  ---Answers the oldest held read alone.
  function t.answer_one()
    table.remove(t.objects.held, 1)()
  end
  return t
end

---Runs `fn` with vim.schedule collecting instead of scheduling: the errors the scheduled functions raise.
local function surfaced(fn)
  local real, scheduled = vim.schedule, {}
  vim.schedule = function(f)
    scheduled[#scheduled + 1] = f
  end
  local fine, why = xpcall(fn, debug.traceback)
  vim.schedule = real
  truthy(fine, why)
  return vim.tbl_map(function(f)
    local returned, e = pcall(f)
    eq(false, returned, "only a defect is scheduled")
    return tostring(e)
  end, scheduled)
end

-- Reads -------------------------------------------------------------------------------------------------------

describe("Placements reads", function()
  it("reads a RIGHT item's file at its commit and at the head, with the plan's need", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }, { note("n", C) }))
    t.p:loaded(PR)
    eq({}, t.objects.calls, "a load alone reads nothing")
    eq({ { d = 6, n = 3 } }, t.ask())
    eq({ "c:a.lua", "2:a.lua" }, t.shown())
    eq({ object_need.pr_oids(7, { C }).value }, t.objects.needs)
  end)

  it("reads a LEFT draft from the merge base of the PR's base and its commit, to the span's base", function()
    local t = tab(doc_of({ draft("d", "LEFT", C) }))
    t.p:loaded(PR)
    eq({ { d = 5 } }, t.ask())
    eq({ { name = "merge_base", args = { PR_BASE, C } } }, t.objects.named("merge_base"))
    eq({ "f:a.lua", "1:a.lua" }, t.shown())
  end)

  it("reads a LEFT draft on a renamed file at the path each base has it: the renames up to its commit, and up to the head", function()
    local t = tab(doc_of({ draft("d", "LEFT", C) }), { answers = {
      show = function(rev, path)
        local at = ({ [FORK] = "first.lua", [BASE] = "second.lua" })[rev]
        return path == at and show(rev) or failure("no " .. path)
      end,
      merge_base = ok(FORK),
      diff_files = function(base, head)
        local from = ({ [FORK .. C] = "first.lua", [BASE .. HEAD] = "second.lua" })[base .. head]
        return from and ok({ { path = "a.lua", status = "R", previous_path = from } }) or failure("another diff")
      end,
    } })
    t.p:loaded(PR)
    eq({ { d = 5 } }, t.ask())
    eq({ "f:first.lua", "1:second.lua" }, t.shown())
    eq({}, t.said)
  end)

  it("a RIGHT item asks git for no renamed file: its path is the head's", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }, { note("n", C) }))
    t.p:loaded(PR)
    t.ask()
    eq(0, t.objects.count("diff_files"))
  end)

  it("a LEFT draft on a commits span is outdated with no read, and its one warning says why", function()
    local t = tab(doc_of({ draft("d", "LEFT", C) }))
    t.p:loaded(COMMITS)
    eq({ { d = "outdated: unreadable" } }, t.ask())
    eq({}, t.objects.calls)
    local why = ("local operation review.drift failed: a LEFT-side line at %s has no PR base"):format(C)
    eq({ { warning("1 draft", "is", "a.lua", why), WARN } }, t.said)
  end)

  it("AS-016: two placements asking for the same item drift while its read is out share that one read", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true })
    t.p:loaded(PR)
    local one, two = t.ask(), t.ask()
    eq({ "c:a.lua" }, t.shown())
    eq({ {}, {} }, { one, two })
    t.objects.release()
    eq({ { { d = 6 } }, { { d = 6 } } }, { one, two })
    eq({ "c:a.lua", "2:a.lua" }, t.shown())
  end)

  it("the panel and the signs placing the same items read half of what two owners would", function()
    local function loaded_tab()
      local t = tab(doc_of({ draft("d1", "RIGHT", C), draft("d2", "RIGHT", C, "b.lua"), draft("d3", "LEFT", C) }))
      t.p:loaded(PR)
      return t
    end
    local shared, panel, signs = loaded_tab(), loaded_tab(), loaded_tab()
    eq(shared.ask(), shared.ask())
    eq(panel.ask(), signs.ask())
    eq({ 9, 18 }, { #shared.objects.calls, #panel.objects.calls + #signs.objects.calls })
  end)

  it("reads each key once per span: later placements use it, a new span reads it again", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }))
    t.p:loaded(PR)
    t.ask()
    t.p:forget_unreadable()
    t.doc = put(t.doc, { draft("e", "RIGHT", C) })
    eq({ { d = 6, e = 6 } }, t.ask())
    eq({ "c:a.lua", "2:a.lua" }, t.shown())
    t.p:loaded(PR2)
    eq({ { d = 9, e = 9 } }, t.ask())
    eq({ "c:a.lua", "2:a.lua", "c:a.lua", "4:a.lua" }, t.shown())
  end)

  it("a failure at any of a read's steps makes the item outdated and ends that read", function()
    local function no_head(rev)
      return rev == HEAD and failure("no head") or show(rev)
    end
    for _, case in ipairs({
      { side = "LEFT", answers = { merge_base = failure("no base"), show = show }, reads = 1 },
      { side = "LEFT", answers = { merge_base = ok(FORK), diff_files = failure("no changes"), show = show }, reads = 2 },
      { side = "RIGHT", answers = { show = failure("no blob") }, reads = 1 },
      { side = "RIGHT", answers = { show = no_head }, reads = 2 },
    }) do
      local t = tab(doc_of({ draft("d", case.side, C) }), { answers = case.answers })
      t.p:loaded(PR)
      eq({ { d = "outdated: unreadable" } }, t.ask())
      eq({ case.reads, 1 }, { #t.objects.calls, #t.said })
    end
  end)
end)

-- Spans -------------------------------------------------------------------------------------------------------

describe("Placements spans", function()
  it("a call before the first span waits for it, and for its reads", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true })
    local got = t.ask()
    t.p:forget_unreadable()
    eq({ {}, {} }, { got, t.objects.calls })
    t.p:loaded(PR)
    eq({}, got)
    t.objects.release()
    eq({ { d = 6 } }, got)
  end)

  it("a call before the first span with nothing to read is answered by the load itself", function()
    local t = tab(doc_of({ draft("d", "RIGHT", HEAD), fx.file_draft("f") }))
    local one, two = t.ask(), t.ask()
    eq({ {}, {} }, { one, two })
    t.p:loaded(PR)
    eq({ { { d = 4, f = "file" } }, { { d = 4, f = "file" } } }, { one, two })
    eq({}, t.objects.calls)
  end)

  it("a read held across a second load changes nothing and warns nothing; its call is answered for the new span", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true })
    t.objects.answers.show = failure("the first span's")
    t.p:loaded(PR)
    local got = t.ask()
    t.objects.answers.show = show
    t.p:loaded(PR2)
    eq({ "c:a.lua", "c:a.lua" }, t.shown())
    t.answer_one() -- the first span's failure: taken for the new span's, it would settle its read
    eq({ {}, {} }, { got, t.said })
    t.objects.release()
    eq({ { { d = 9 } }, {} }, { got, t.said })
  end)

  it("a first span's read answering after the new span's is dropped too", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true })
    t.objects.answers.show = failure("the first span's")
    t.p:loaded(PR)
    local got = t.ask()
    local old = table.remove(t.objects.held, 1)
    t.objects.answers.show = show
    t.p:loaded(PR2)
    t.objects.release()
    eq({}, surfaced(old))
    eq({ { { d = 9 } }, {} }, { got, t.said })
    eq({ { d = 9 } }, t.ask())
  end)

  it("a reload that failed loads nothing: placements stay on the span before it", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }))
    t.p:loaded(PR)
    t.ask()
    t.p:forget_unreadable() -- all that a failed R or FocusGained reload does here
    eq({ { d = 6 } }, t.ask())
    eq(2, #t.objects.calls)
  end)

  it("a worktree span leaves line drafts and commit notes out, with no read and no warning", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C), draft("l", "LEFT", C), fx.file_draft("f") }, { note("c", C), note("w") }))
    t.p:loaded(WORKTREE)
    eq({ { f = "file", w = 1 } }, t.ask())
    eq({ {}, {} }, { t.objects.calls, t.said })
  end)

  it("a caller that loads another span while it is answered: the calls ready with it are answered for that one", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true })
    t.objects.answers.show = failure("the first span's")
    t.p:loaded(PR)
    t.p:placed(function()
      t.objects.answers.show = show
      t.p:loaded(PR2)
    end)
    local got = t.ask()
    t.answer_one()
    eq({ {}, {} }, { got, t.said })
    t.objects.release()
    eq({ { { d = 9 } }, {} }, { got, t.said })
  end)
end)

-- Working-tree notes and first ranges ------------------------------------------------------------------------

describe("Placements working-tree notes", function()
  ---The relocation kind of the tab's only note.
  local function kind_of(t)
    local kind
    t.p:placed(function(p)
      kind = p.notes[1].relocation.kind
    end)
    return kind
  end

  ---Moves note `w` and its code to line `first`, as a relocation stores it.
  local function relocate(t, first)
    local n = note("w")
    n.range = { first = first, last = first + 1 }
    t.doc = put(t.doc, nil, { n })
    t.content["a.lua"] = file(first - 1)
  end

  it("stand on the content the tab has for their file, outdated once their code is gone", function()
    local t = tab(doc_of(nil, { note("w") }))
    t.p:loaded(WORKTREE)
    eq("anchored", kind_of(t), "no content")
    t.content["a.lua"] = file(0)
    eq("anchored", kind_of(t))
    t.content["a.lua"] = { "other" }
    eq("outdated", kind_of(t))
  end)

  it("a note relocated since the load, or since a placement, is moved, in later spans too", function()
    local at_load = tab(doc_of(nil, { note("w") }))
    at_load.p:loaded(WORKTREE)
    relocate(at_load, 3)
    eq("drifted", kind_of(at_load))
    at_load.p:loaded(WORKTREE)
    eq("drifted", kind_of(at_load))

    local at_placed = tab(doc_of())
    at_placed.p:loaded(WORKTREE)
    at_placed.doc = put(at_placed.doc, nil, { note("w") })
    at_placed.ask()
    relocate(at_placed, 3)
    eq("drifted", kind_of(at_placed))
  end)

  it("remember keeps the range of a note first seen just before its relocation, and never a later one", function()
    for _, remembered in ipairs({ true, false }) do
      local t = tab(doc_of())
      t.p:loaded(WORKTREE)
      t.doc = put(t.doc, nil, { note("w") })
      if remembered then
        t.p:remember()
      end
      relocate(t, 3)
      t.p:remember()
      eq(remembered and "drifted" or "anchored", kind_of(t), remembered and "remembered" or "control: first seen moved")
    end
  end)
end)

-- Warnings ---------------------------------------------------------------------------------------------------

describe("Placements warnings", function()
  it("says one line per path and commit, once per span until forgotten or loaded again", function()
    local doc = doc_of({ draft("d", "RIGHT", C), draft("b", "RIGHT", C, "b.lua") }, { note("n", C) })
    local t = tab(doc, { answers = { show = failure("gone") } })
    ---How many lines were said and files read so far.
    local function counts()
      return { said = #t.said, read = #t.objects.calls }
    end
    t.p:loaded(PR)
    eq({ { d = "outdated: unreadable", b = "outdated: unreadable", n = "outdated: unreadable" } }, t.ask())
    local why = "local operation show failed: gone"
    eq({
      { warning("1 draft", "is", "b.lua", why), WARN }, -- as the reads settled: draft b's, then d's
      { warning("1 draft and 1 note", "are", "a.lua", why), WARN },
    }, t.said)
    t.ask()
    eq({ said = 2, read = 2 }, counts())

    t.p:forget_unreadable()
    eq({ said = 2, read = 2 }, counts(), "forgetting alone reads and says nothing")
    t.ask()
    eq({ said = 4, read = 4 }, counts())
    t.p:loaded(PR)
    t.ask()
    eq({ said = 6, read = 6 }, counts())

    t.objects.answers.show = show
    t.p:forget_unreadable()
    eq({ { d = 6, b = 6, n = 3 } }, t.ask())
    eq(6, #t.said)
  end)

  it("LEFT and RIGHT of one file failing one after the other give one line, with the LEFT reason", function()
    local t = tab(doc_of({ draft("l", "LEFT", C), draft("r", "RIGHT", C) }), {
      hold = true,
      answers = { merge_base = failure("left"), show = failure("right") },
    })
    t.p:loaded(PR)
    local got = t.ask()
    t.answer_one()
    eq({ {}, {} }, { got, t.said })
    t.answer_one()
    eq({ { l = "outdated: unreadable", r = "outdated: unreadable" } }, got)
    eq({ { warning("2 drafts", "are", "a.lua", "local operation show failed: left"), WARN } }, t.said)
  end)
end)

-- Closed tabs ------------------------------------------------------------------------------------------------

describe("Placements of a closed tab", function()
  it("AS-021: a read answering after the tab closed answers nobody and warns nothing", function()
    for _, open in ipairs({ true, false }) do
      local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true, answers = { show = failure("gone") } })
      t.p:loaded(PR)
      local got = t.ask()
      t.open = open
      t.objects.release()
      eq(open and { 1, 1 } or { 0, 0 }, { #got, #t.said }, open and "control: still open" or "closed")
    end
  end)

  it("FR-031: a tab that closes during the first of its reads: that read ends and the others never start", function()
    for _, open in ipairs({ true, false }) do
      local t
      t = tab(doc_of({ draft("a", "RIGHT", C), draft("b", "RIGHT", C, "b.lua") }), {
        answers = {
          show = function(rev)
            t.open = open
            return rev == C and failure("gone") or show(rev)
          end,
        },
      })
      t.p:loaded(PR)
      local got = t.ask()
      local expected = open and { 2, 1, 2 } or { 1, 0, 0 }
      eq(expected, { #t.shown(), #got, #t.said }, open and "control: still open" or "closed")
    end
  end)

  it("a placement asked for after the tab closed reads, answers and says nothing", function()
    for _, span in ipairs({ PR, COMMITS }) do
      local t = tab(doc_of({ draft("l", "LEFT", C) }))
      t.p:loaded(span)
      t.open = false
      eq({}, t.ask())
      eq({ {}, {} }, { t.objects.calls, t.said })
    end
  end)

  it("a caller that closes the tab while it is answered: no other caller is answered and nothing is said", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true, answers = { show = failure("gone") } })
    t.p:loaded(PR)
    t.p:placed(function()
      t.open = false
    end)
    local got = t.ask()
    t.objects.release()
    eq({ {}, {} }, { got, t.said })
  end)

  it("a tab's token goes false only in Review's close: its key is bumped once, and dropped there alone", function()
    local code = scan.mask(scan.read("lua/lookout/orchestrator/review.lua"), { strings = true })
    local _, bumps = code:gsub("gens:bump%(", "")
    local _, drops = code:gsub("gens:drop%(", "")
    eq({ 1, 1 }, { bumps, drops })
    local close = truthy(code:match("\n  function self:close%(.-\n  end\n"), "Review has no close")
    truthy(close:find("gens:drop(", 1, true), "close drops the tab's key")
  end)
end)

-- Defects ----------------------------------------------------------------------------------------------------

describe("Placements defects", function()
  ---A tab with one draft to read, whose port's `show` hands its callback and answer to `respond`.
  local function answered_by(respond)
    local t = tab(doc_of({ draft("d", "RIGHT", C) }))
    t.objects.reads = function()
      return {
        show = function(rev, _, cb)
          respond(cb, show(rev))
        end,
      }
    end
    t.p:loaded(PR)
    return t
  end

  it("a port answering twice at once raises through the flow's handler, onto the main loop", function()
    local t = answered_by(function(cb, r)
      cb(r)
      cb(r)
    end)
    local raised = surfaced(t.ask)
    eq(1, #raised)
    truthy(raised[1]:find("answered twice", 1, true), raised[1])
  end)

  it("a port answering twice later raises in the port, and the call was answered once", function()
    local answers = {}
    local t = answered_by(function(cb, r)
      answers[#answers + 1] = function()
        cb(r)
      end
    end)
    local got = t.ask()
    answers[1]()
    answers[2]()
    eq({ { d = 6 } }, got)
    local fine, e = pcall(answers[2])
    eq(false, fine)
    truthy(tostring(e):find("answered twice", 1, true), tostring(e))
    eq({ { d = 6 } }, got)
  end)

  it("a caller raising as it is answered: the others are answered, the warning said, and the raise surfaces with its traceback", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true, answers = { show = failure("gone") } })
    t.p:loaded(PR)
    local before = t.ask()
    local function broken_caller()
      error("the caller broke")
    end
    t.p:placed(broken_caller)
    local after = t.ask()
    local raised = surfaced(t.objects.release)
    local outdated = { { d = "outdated: unreadable" } }
    eq({ outdated, outdated }, { before, after })
    eq({ { warning("1 draft", "is", "a.lua", "local operation show failed: gone"), WARN } }, t.said)
    eq(1, #raised)
    truthy(raised[1]:find("the caller broke", 1, true), raised[1])
    truthy(raised[1]:find("stack traceback", 1, true), raised[1])
    truthy(raised[1]:find("placements_spec.lua:%d+: in function"), "the caller's own frame: " .. raised[1])
    eq(outdated, t.ask(), "the tab goes on")
  end)

  it("a caller raising as a load or its own call answers it: neither unwinds, and the raise surfaces", function()
    local t = tab(doc_of({ fx.file_draft("f") }))
    local function broken_caller()
      error("the caller broke")
    end
    t.p:placed(broken_caller)
    local got = t.ask()
    local raised = surfaced(function()
      t.p:loaded(PR)
      t.p:placed(broken_caller)
    end)
    eq({ { f = "file" } }, got)
    eq(2, #raised)
  end)

  ---pcall(fn) with the machine calling every event illegal.
  local function with_illegal(fn)
    local real = machine.transition
    machine.transition = function(h, e)
      return { ok = false, illegal = { from = h.kind, event = e.kind } }
    end
    local fine, e = pcall(fn)
    machine.transition = real
    return fine, tostring(e)
  end

  it("an illegal step raises, naming the holder and the event; a read's answer through the handler", function()
    local t = tab(doc_of({ draft("d", "RIGHT", C) }), { hold = true })
    local fine, e = with_illegal(function()
      t.p:loaded(PR)
    end)
    eq(false, fine)
    truthy(e:find("load while unloaded", 1, true), e)

    t.p:loaded(PR)
    local got = t.ask()
    local raised = surfaced(function()
      with_illegal(t.objects.release)
    end)
    eq({ 1, 0 }, { #raised, #got })
    truthy(raised[1]:find("answer while loaded", 1, true), raised[1])
  end)
end)

-- Histories --------------------------------------------------------------------------------------------------

describe("Placements histories", function()
  local OPS = { "ask", "ask", "answer", "answer", "answer", "load", "forget" }

  it("property: every call is answered once, for the span then loaded, through one read per key and span", function()
    property(function(rand)
      local ops = {}
      for i = 1, rand(1, 20) do
        ops[i] = { kind = OPS[rand(1, #OPS)], at = rand(1, 100) }
      end
      return ops
    end, function(ops)
      local t = tab(doc_of({ draft("d", "RIGHT", C), draft("l", "LEFT", C) }, { note("n", C) }), { hold = true })
      local span, loads, calls = nil, 0, {}
      local function load(to)
        span, loads = to, loads + 1
        t.p:loaded(to)
      end
      for _, op in ipairs(ops) do
        if op.kind == "ask" then
          local got = {}
          calls[#calls + 1] = got
          t.p:placed(function(p)
            got[#got + 1] = { added = ADDED[span.head], at = where(p) }
          end)
        elseif op.kind == "answer" and #t.objects.held > 0 then
          table.remove(t.objects.held, op.at % #t.objects.held + 1)()
        elseif op.kind == "load" then
          load(op.at % 2 == 0 and PR or PR2)
        elseif op.kind == "forget" then
          t.p:forget_unreadable()
        end
      end
      load(PR)
      t.objects.release()
      for _, got in ipairs(calls) do
        eq(1, #got)
        eq({ d = 4 + got[1].added, l = 5, n = 1 + got[1].added }, got[1].at)
      end
      truthy(t.objects.count("merge_base") <= loads, "a LEFT key read twice in a span")
      truthy(t.objects.count("show") <= 4 * loads, "a key read twice in a span")
      eq({}, t.said)
    end)
  end)
end)

-- Structure --------------------------------------------------------------------------------------------------

describe("Placements in the module graph", function()
  it("requires no submission positioning and no core/placement", function()
    local src = scan.mask(scan.read("lua/lookout/orchestrator/placements.lua"))
    for _, name in ipairs({ "lookout.core.submit", "lookout.orchestrator.comments", "lookout.core.placement" }) do
      eq({}, scan.find_all(src, scan.require_patterns(name)), name)
    end
  end)

  it("setup hands the wiring modules the constructor of a tab's Placements", function()
    local names, handed = { "overlay", "review", "comments", "history", "integrations" }, {}
    local function forget()
      package.loaded["lookout"] = nil
      for _, name in ipairs(names) do
        package.preload["lookout.wiring." .. name], package.loaded["lookout.wiring." .. name] = nil, nil
      end
    end
    forget()
    for _, name in ipairs(names) do
      package.preload["lookout.wiring." .. name] = function()
        return {
          attach = function(deps)
            handed[name] = deps.placements
          end,
        }
      end
    end
    local fine, why = pcall(function()
      require("lookout").setup({})
    end)
    forget()
    truthy(fine, why)
    eq(require("lookout.orchestrator.placements").new, handed.review) -- the world reloads lookout between cases
  end)
end)
