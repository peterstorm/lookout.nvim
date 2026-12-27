-- core/placements_machine: LC-2, one review tab's item-drift reads, waiting placed calls and warnings as a
-- typed reducer (AD-1, FR-021 to FR-023, FR-025). Pure: a step's effects are data, so `play` below stands in
-- for the orchestrator with plain tables.
--
-- DECLARED is the plan's LC-2 transition table, and key_on the plan's item-to-key rule, both written out
-- independently of the code, so the properties check the machine against the plan rather than against itself.

local machine = require("lookout.core.placements_machine")
local drift = require("lookout.core.drift")
local first_ranges = require("lookout.core.first_ranges")
local review_doc = require("lookout.core.review_doc")
local fx = require("core.support.review_doc")
local contract = require("core.support.contract")

---event kind -> { from-holder kind -> destination kind }
local DECLARED = {
  load = { unloaded = "loaded", loaded = "loaded" },
  ask = { unloaded = "unloaded", loaded = "loaded" },
  forget_unreadable = { unloaded = "unloaded", loaded = "loaded" },
  answer = { loaded = "loaded" },
}

local BASE, HEAD, PR_BASE = ("1"):rep(40), ("2"):rep(40), ("3"):rep(40)
local C, C2 = ("c"):rep(40), ("d"):rep(40)
---A commit no object need can be built from: its key is refused, never read.
local BAD = "not-a-sha"

local PR = { kind = "pr", base = BASE, head = HEAD, pr = { number = 7, base_oid = PR_BASE } }
local COMMITS = { kind = "commits", base = BASE, head = HEAD }
local WORKTREE = { kind = "worktree", base = BASE, root = "/repo" }

-- Items and documents -------------------------------------------------------------------------------------

---A line draft on line 4.
local function draft(id, side, commit, path)
  local d = fx.line_draft(id, path or "a.lua")
  d.side, d.commit = side, commit
  return d
end

---A lines note on lines 1-2, written at `commit`, or on the working tree when nil.
local function note(id, commit, path)
  local n = fx.lines_note(id, path or "a.lua")
  n.rev = commit and { kind = "commit", sha = commit } or { kind = "worktree" }
  return n
end

---A document of `drafts` and `notes`, those whose id is in `gone` deleted again.
local function doc_of(drafts, notes, gone)
  local puts, deletes = {}, {}
  local function add(kind, items)
    for _, item in ipairs(items or {}) do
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

local NO_ITEMS = doc_of()

---A section's live values, by id.
local function live(section)
  local out = {}
  for _, item in vim.spairs(section) do
    out[#out + 1] = item.value
  end
  return out
end

---The key of the item drift `item` is placed through on `span`; nil when it is placed without one, or not
---at all.
local function key_on(span, item)
  if span.kind == "worktree" or item.kind == "file" or (item.rev and item.rev.kind == "worktree") then
    return nil
  end
  local commit = item.commit or item.rev.sha
  return commit ~= span.head and { side = item.side or "RIGHT", commit = commit, path = item.path } or nil
end

---A key, and the (path, commit) a key or a warning is about, as one word.
local function word(key)
  return key.side .. " " .. key.commit .. " " .. key.path
end
local function pair(k)
  return k.commit .. " " .. k.path
end

-- Steps and answers ---------------------------------------------------------------------------------------

---A caller the machine may only store, carry and return: reading a field of it, writing one or calling it
---raises.
local function caller()
  local function refuse()
    error("the machine looked into a caller")
  end
  return setmetatable({}, { __index = refuse, __newindex = refuse, __call = refuse })
end

---The step of a legal event.
local function step(h, e)
  local s = machine.transition(h, e)
  truthy(s.ok, "expected a legal step: " .. vim.inspect(s.illegal))
  return s
end

local function loaded(span, doc)
  return step(machine.EMPTY, { kind = "load", span = span, doc = doc or NO_ITEMS }).holder
end

local FILE = { "1", "2", "3", "4", "5", "6" }

---A read's answer: `by` lines were added above the file's old lines.
local function moved_by(by)
  local now = {}
  for i = 1, by do
    now[i] = "added " .. i
  end
  return { ok = true, value = drift.compute(FILE, vim.list_extend(now, FILE)) }
end

local function failed(why)
  return { ok = false, error = { kind = "local_failed", op = "show", detail = why } }
end

---The answer of the read `plan` started in `h`'s generation.
local function answer(h, plan, result, doc)
  return { kind = "answer", generation = h.generation, key = plan.key, result = result, doc = doc }
end

---`doc` asked over `span`: the holder, the plans started, by side.
local function asked(span, doc)
  local s = step(loaded(span), { kind = "ask", doc = doc, caller = caller() })
  local by_side = {}
  for _, p in ipairs(s.effects.start) do
    by_side[p.key.side] = p
  end
  return s.holder, by_side
end

---The Read of each key `h` holds, by the key's word.
local function reads_of(h)
  local out = {}
  for _, entry in pairs(h.kind == "loaded" and h.reads or {}) do
    out[word(entry.key)] = entry.read
  end
  return out
end

---The callers `h` holds.
local function held(h)
  return h.kind == "unloaded" and h.unplanned or vim.tbl_map(function(w)
    return w.caller
  end, h.waiters)
end

local function placed(h, doc, first, content)
  return machine.placed(h, doc, first or first_ranges.EMPTY, function(path)
    return content and content[path]
  end)
end

-- Histories -----------------------------------------------------------------------------------------------

local function pick(rand, list)
  return list[rand(1, #list)]
end

---A document over few keys, so items share them and both sides of a (path, commit) are common.
local function gen_doc(rand)
  local drafts, notes, gone = {}, {}, {}
  for i = 1, rand(0, 4) do
    local d = draft("d" .. i, pick(rand, { "LEFT", "RIGHT" }), pick(rand, { HEAD, C, C, C2, BAD }), pick(rand, { "a.lua", "b.lua" }))
    drafts[i] = rand(1, 6) == 1 and fx.file_draft(d.id) or d
    gone[d.id] = rand(1, 5) == 1 or nil
  end
  for i = 1, rand(0, 4) do
    local n = note("n" .. i, pick(rand, { HEAD, C, C, C2, BAD, false }) or nil, pick(rand, { "a.lua", "b.lua" }))
    notes[i] = rand(1, 6) == 1 and fx.file_note(n.id) or n
    gone[n.id] = rand(1, 5) == 1 or nil
  end
  return doc_of(drafts, notes, gone)
end

local OPS = { "load", "ask", "ask", "ask", "forget_unreadable", "answer", "answer", "answer", "answer", "answer" }

---A tab's history: what happens in order, each with the document at that moment. An `answer` picks one of
---the reads out when it is played, a superseded generation's included.
local function gen_history(rand)
  local ops, doc = {}, gen_doc(rand)
  for i = 1, rand(1, 24) do
    doc = rand(1, 3) == 1 and gen_doc(rand) or doc
    ops[i] = {
      kind = pick(rand, OPS),
      doc = doc,
      span = pick(rand, { PR, PR, COMMITS, WORKTREE }),
      pick = rand(0, 1000),
      result = rand(1, 2) == 1 and failed("why " .. i) or moved_by(rand(0, 3)),
    }
  end
  return ops
end

---Plays `ops` as the orchestrator would: each started read answers at most once, for the generation it was
---started in. `observe(before, event, step)` sees every step. Returns three values: the holder after `ops`;
---drain(op), which answers every read still out with op's result and document; and take(event), which plays
---one more event. Both go on from that holder, and `observe` sees their steps too.
local function play(ops, observe)
  local h, out = machine.EMPTY, {}
  local function take(e)
    local s = step(h, e)
    if observe then
      observe(h, e, s)
    end
    h = s.holder
    for _, p in ipairs(s.stale and {} or s.effects.start) do
      out[#out + 1] = answer(h, p)
    end
  end
  local function take_answer(op)
    local e = table.remove(out, op.pick % #out + 1)
    e.result, e.doc = op.result, op.doc
    take(e)
  end
  for _, op in ipairs(ops) do
    if op.kind == "answer" then
      if #out > 0 then
        take_answer(op)
      end
    elseif op.kind == "load" then
      take({ kind = "load", span = op.span, doc = op.doc })
    elseif op.kind == "ask" then
      take({ kind = "ask", doc = op.doc, caller = caller() })
    else
      take({ kind = "forget_unreadable" })
    end
  end
  return h, function(op)
    while #out > 0 do
      take_answer(op)
    end
  end, take
end

-- The transition table ------------------------------------------------------------------------------------

describe("LC-2 transitions", function()
  local KINDS = { "load", "ask", "forget_unreadable", "answer", "unload", "abandon" }

  it("property: exactly the declared (holder, event) pairs are accepted, each to its declared kind", function()
    property(function(rand)
      return { ops = gen_history(rand), doc = gen_doc(rand) }
    end, function(c)
      for _, h in ipairs({ machine.EMPTY, (play(c.ops)) }) do
        for _, kind in ipairs(KINDS) do
          local e = { kind = kind, doc = c.doc, span = PR, caller = caller(), result = moved_by(1) }
          e.generation, e.key = h.generation or 1, { side = "RIGHT", commit = C, path = "a.lua" }
          local to = DECLARED[kind] and DECLARED[kind][h.kind]
          local s = machine.transition(h, e)
          if kind == "answer" and to and (reads_of(h)[word(e.key)] or {}).kind ~= "reading" then
            to = nil -- an answer to no read that is out
          end
          if to then
            eq({ true, to }, { s.ok, s.holder.kind })
          else
            eq({ ok = false, illegal = { from = h.kind, event = kind } }, s)
          end
        end
      end
    end)
  end)

  it("refuses an answer while unloaded, a second answer, and an answer to a key never asked for", function()
    local doc = doc_of({ draft("d", "RIGHT", C) })
    local h, plans = asked(PR, doc)
    local e = answer(h, plans.RIGHT, moved_by(1), doc)
    local illegal = { ok = false, illegal = { from = "loaded", event = "answer" } }
    eq({ ok = false, illegal = { from = "unloaded", event = "answer" } }, machine.transition(machine.EMPTY, e))
    eq(illegal, machine.transition(step(h, e).holder, e))
    eq(illegal, machine.transition(loaded(PR), e))
    eq(illegal, machine.transition(h, vim.tbl_extend("force", e, { generation = h.generation + 1 })))
  end)

  it("property: no step changes the holder, the document or the event it was given", function()
    property(40, gen_history, function(ops)
      local given = vim.deepcopy(machine.EMPTY)
      play(ops, function(before, e, s)
        eq(given, before)
        local event = vim.deepcopy(e)
        machine.transition(before, e)
        eq(event, e)
        eq(given, before)
        given = vim.deepcopy(s.holder)
      end)
    end)
  end)
end)

-- Reads ---------------------------------------------------------------------------------------------------

describe("LC-2 reads", function()
  it("two placements asking for the same item drift while its read is out share the one read and its answer", function()
    local doc = doc_of({ draft("d", "RIGHT", C) }, { note("n", C) })
    local one, two = caller(), caller()
    local first = step(loaded(PR), { kind = "ask", doc = doc, caller = one })
    eq({ 1, "show" }, { #first.effects.start, first.effects.start[1].kind })
    local second = step(first.holder, { kind = "ask", doc = doc, caller = two })
    eq({}, second.effects.start)
    eq({}, second.effects.ready)
    local done = step(second.holder, answer(second.holder, first.effects.start[1], moved_by(2), doc))
    eq(2, #done.effects.ready)
    truthy(rawequal(one, done.effects.ready[1]) and rawequal(two, done.effects.ready[2]), "both asked callers, in order")
    eq({}, done.holder.waiters)
  end)

  it("a refused plan settles unreadable in its own step: nothing starts, its caller is ready, its warning is said", function()
    local s = step(loaded(COMMITS), { kind = "ask", doc = doc_of({ draft("d", "LEFT", C) }), caller = caller() })
    eq({ 0, 1, 1 }, { #s.effects.start, #s.effects.ready, #s.effects.warn })
    eq("review.drift", s.effects.warn[1].error.op)
  end)

  it("property: a key is started only when absent, so once per generation until forgotten; a refused plan never", function()
    property(gen_history, function(ops)
      local started = {}
      play(ops, function(before, e, s)
        if e.kind == "load" then
          started = {}
        elseif e.kind == "forget_unreadable" then
          for w, read in pairs(reads_of(before)) do
            started[w] = read.kind ~= "unreadable" and started[w] or nil
          end
        end
        for _, p in ipairs(s.stale and {} or s.effects.start) do
          truthy(p.kind ~= "refused", "a refused plan is never read")
          truthy(not started[word(p.key)], "started twice: " .. word(p.key))
          started[word(p.key)] = true
          eq("reading", reads_of(s.holder)[word(p.key)].kind)
        end
      end)
    end)
  end)

  it("property: a loaded span starts with no read of the span before it: only what its own step planned", function()
    property(gen_history, function(ops)
      local generation = 0
      play(ops, function(before, e, s)
        if e.kind == "load" then
          generation = generation + 1
          eq(generation, s.holder.generation)
          local started = {}
          for _, p in ipairs(s.effects.start) do
            started[word(p.key)] = true
          end
          for w, read in pairs(reads_of(s.holder)) do
            eq(started[w] and "reading" or "unreadable", read.kind)
            truthy(#held(before) > 0, "nothing is read until a placement asks")
          end
        end
      end)
    end)
  end)

  it("property: forget_unreadable drops the unreadable keys and the warned pairs, and nothing else", function()
    property(gen_history, function(ops)
      local h = play(ops)
      local s = step(h, { kind = "forget_unreadable" })
      eq({ start = {}, ready = {}, warn = {} }, s.effects)
      if h.kind == "unloaded" then
        return eq(h, s.holder)
      end
      local expected = vim.deepcopy(h)
      expected.warned = {}
      for id, entry in pairs(h.reads) do
        expected.reads[id] = entry.read.kind ~= "unreadable" and entry or nil
      end
      eq(expected, s.holder)
    end)
  end)

  it("property: every key read, held or waited for is the key of some live item of a step's document", function()
    property(gen_history, function(ops)
      local known = {}
      play(ops, function(_, e, s)
        if s.holder.kind == "unloaded" or s.stale then
          return
        end
        known = e.kind == "load" and {} or known
        for _, section in ipairs(e.doc and { e.doc.drafts, e.doc.notes } or {}) do
          for _, item in ipairs(live(section)) do
            local key = key_on(s.holder.span, item)
            if key then
              known[word(key)] = key
            end
          end
        end
        for _, entry in pairs(s.holder.reads) do
          eq(known[word(entry.key)], entry.key)
        end
        for _, w in ipairs(s.holder.waiters) do
          for _, id in ipairs(w.keys) do
            truthy(s.holder.reads[id] or e.kind == "forget_unreadable", "a waiter's id names a read")
          end
        end
      end)
    end)
  end)

  it("a path that spells another key cannot collide with it", function()
    local doc = doc_of({ draft("d1", "RIGHT", C, "a b"), draft("d2", "RIGHT", C, "a"), draft("d3", "RIGHT", C, "a\nb") })
    eq(3, #step(loaded(PR), { kind = "ask", doc = doc, caller = caller() }).effects.start)
  end)
end)

-- Callers -------------------------------------------------------------------------------------------------

describe("LC-2 callers", function()
  it("a call before the first span waits without keys, then is planned over the span and answered with its read", function()
    local doc, c = doc_of({ draft("d", "RIGHT", C) }), caller()
    local waiting = step(machine.EMPTY, { kind = "ask", doc = doc, caller = c })
    eq({ start = {}, ready = {}, warn = {} }, waiting.effects)
    truthy(rawequal(c, waiting.holder.unplanned[1]))
    local s = step(waiting.holder, { kind = "load", span = PR, doc = doc })
    eq({ 1, 0 }, { #s.effects.start, #s.effects.ready })
    truthy(rawequal(c, step(s.holder, answer(s.holder, s.effects.start[1], moved_by(1), doc)).effects.ready[1]))
  end)

  it("callers carried from before the first span with nothing to read are ready at the load, in order", function()
    local one, two = caller(), caller()
    local waiting = step(machine.EMPTY, { kind = "ask", doc = NO_ITEMS, caller = one })
    waiting = step(waiting.holder, { kind = "ask", doc = NO_ITEMS, caller = two })
    eq({}, waiting.effects.ready)
    local s = step(waiting.holder, { kind = "load", span = WORKTREE, doc = NO_ITEMS })
    eq({ 0, 2, 0 }, { #s.effects.start, #s.effects.ready, #s.holder.waiters })
    truthy(rawequal(one, s.effects.ready[1]) and rawequal(two, s.effects.ready[2]), "both carried callers, in order")
  end)

  it("a caller carried from before the first span whose every plan is refused is ready at the load, with its warning", function()
    local doc, c = doc_of({ draft("d1", "LEFT", C), draft("d2", "RIGHT", BAD) }), caller()
    local waiting = step(machine.EMPTY, { kind = "ask", doc = doc, caller = c })
    local s = step(waiting.holder, { kind = "load", span = COMMITS, doc = doc })
    eq({ 0, 1, 0, 2 }, { #s.effects.start, #s.effects.ready, #s.holder.waiters, #s.effects.warn })
    truthy(rawequal(c, s.effects.ready[1]))
  end)

  it("a caller carried from before the first span with a refused plan and a read waits for the read", function()
    local doc = doc_of({ draft("d1", "LEFT", C), draft("d2", "RIGHT", C) })
    local waiting = step(machine.EMPTY, { kind = "ask", doc = doc, caller = caller() })
    local s = step(waiting.holder, { kind = "load", span = COMMITS, doc = doc })
    eq({ 1, 0, 1 }, { #s.effects.start, #s.effects.ready, #s.holder.waiters })
    eq(1, #step(s.holder, answer(s.holder, s.effects.start[1], moved_by(1), doc)).effects.ready)
  end)

  it("a call still waiting when the span is replaced waits for the new span's read, and the old read's answer is stale", function()
    local doc = doc_of({ draft("d", "RIGHT", C) })
    local old, plans = asked(PR, doc)
    local s = step(old, { kind = "load", span = COMMITS, doc = doc })
    eq({ 1, 0, 1 }, { #s.effects.start, #s.effects.ready, #s.holder.waiters })
    local stale = machine.transition(s.holder, answer(old, plans.RIGHT, failed("late"), doc))
    eq({ ok = true, stale = true, holder = s.holder }, stale)
    truthy(rawequal(s.holder, stale.holder))
  end)

  it("a waiting call whose unreadable key is forgotten is planned again when its other read answers", function()
    local doc = doc_of({ draft("d1", "LEFT", C), draft("d2", "RIGHT", C) })
    local h, plans = asked(PR, doc)
    h = step(h, answer(h, plans.LEFT, failed("gone"), doc)).holder
    h = step(h, { kind = "forget_unreadable" }).holder
    local again = step(h, answer(h, plans.RIGHT, moved_by(1), doc))
    eq({ 1, "LEFT", 0 }, { #again.effects.start, again.effects.start[1].key.side, #again.effects.ready })
    local done = step(again.holder, answer(again.holder, again.effects.start[1], moved_by(1), doc))
    eq({ 1, 0 }, { #done.effects.ready, #done.effects.warn })
    -- The item that needed the forgotten key was deleted: nothing is left to read, so the call is ready.
    local kept = doc_of({ draft("d2", "RIGHT", C) })
    local without = step(h, answer(h, plans.RIGHT, moved_by(1), kept))
    eq({ 0, 1 }, { #without.effects.start, #without.effects.ready })
  end)

  it("property: the holder holds exactly the asked callers not yet ready, each once and in order", function()
    property(gen_history, function(ops)
      local waiting = {}
      play(ops, function(_, e, s)
        if s.stale then
          return
        end
        if e.kind == "ask" then
          waiting[#waiting + 1] = e.caller
        end
        if s.holder.kind == "unloaded" then
          eq({}, s.effects.ready, "nothing is ready before a span")
        end
        for _, c in ipairs(s.effects.ready) do
          local at
          for i, w in ipairs(waiting) do
            at = rawequal(w, c) and i or at
          end
          truthy(at, "a ready caller was waiting")
          table.remove(waiting, at)
        end
        local holding = held(s.holder)
        eq(#waiting, #holding)
        for i, c in ipairs(holding) do
          truthy(rawequal(waiting[i], c), "the same caller")
        end
      end)
    end)
  end)

  it("property: once every read has answered, a last call leaves no caller waiting", function()
    property(gen_history, function(ops)
      local last = ops[#ops]
      local count = { asked = 0, ready = 0 }
      local _, drain, take = play(ops, function(_, e, s)
        count.asked = count.asked + (e.kind == "ask" and 1 or 0)
        count.ready = count.ready + (s.stale and 0 or #s.effects.ready)
      end)
      take({ kind = "load", span = last.span, doc = last.doc })
      drain(last)
      take({ kind = "ask", doc = last.doc, caller = caller() })
      drain(last)
      eq(count.asked, count.ready)
    end)
  end)

  it("property: after a step to a span, the first load included, a caller waits only while one of its reads is out", function()
    property(gen_history, function(ops)
      play(ops, function(_, e, s)
        if s.holder.kind == "unloaded" or s.stale or e.kind == "forget_unreadable" then
          return
        end
        for _, w in ipairs(s.holder.waiters) do
          truthy(vim.iter(w.keys):any(function(id)
            return s.holder.reads[id].read.kind == "reading"
          end), "waits for a read that is out")
        end
      end)
    end)
  end)
end)

-- Warnings ------------------------------------------------------------------------------------------------

describe("LC-2 warnings", function()
  it("LEFT and RIGHT failing in either order is one warning, after both, counting both sides, with LEFT's error", function()
    local doc = doc_of({ draft("d1", "LEFT", C), draft("d2", "RIGHT", C) }, { note("n1", C), note("n2", nil), note("n3", HEAD) })
    for _, order in ipairs({ { "LEFT", "RIGHT" }, { "RIGHT", "LEFT" } }) do
      local h, plans = asked(PR, doc)
      local first = step(h, answer(h, plans[order[1]], failed(order[1]), doc))
      eq({}, first.effects.warn, "waits for the read still out")
      eq(
        { { path = "a.lua", commit = C, drafts = 2, notes = 1, error = failed("LEFT").error } },
        step(first.holder, answer(h, plans[order[2]], failed(order[2]), doc)).effects.warn
      )
    end
  end)

  it("one side failing counts that side's items only, with its error, whichever side answers last", function()
    local doc = doc_of({ draft("d1", "LEFT", C), draft("d2", "RIGHT", C) })
    for _, order in ipairs({ { "LEFT", "RIGHT" }, { "RIGHT", "LEFT" } }) do
      local h, plans = asked(PR, doc)
      local results = { LEFT = moved_by(1), RIGHT = failed("RIGHT") }
      local first = step(h, answer(h, plans[order[1]], results[order[1]], doc))
      eq({}, first.effects.warn)
      eq(
        { { path = "a.lua", commit = C, drafts = 1, notes = 0, error = failed("RIGHT").error } },
        step(first.holder, answer(h, plans[order[2]], results[order[2]], doc)).effects.warn
      )
    end
  end)

  it("a pair whose items were deleted while it was read says nothing and is warned once an item uses it again", function()
    local doc = doc_of({ draft("d", "RIGHT", C) })
    local h, plans = asked(PR, doc)
    local s = step(h, answer(h, plans.RIGHT, failed("gone"), NO_ITEMS))
    eq({ {}, {} }, { s.effects.warn, s.holder.warned })
    local again = step(s.holder, { kind = "ask", doc = doc, caller = caller() })
    eq({ 0, 1 }, { #again.effects.start, #again.effects.warn })
  end)

  it("one step's warnings are listed by path, then commit", function()
    local doc = doc_of({
      draft("d1", "LEFT", C2, "b.lua"), draft("d2", "LEFT", C, "b.lua"),
      draft("d3", "LEFT", C2, "a.lua"), draft("d4", "LEFT", C, "a.lua"),
    })
    local s = step(loaded(COMMITS), { kind = "ask", doc = doc, caller = caller() })
    local function refused(path, commit)
      local detail = ("a LEFT-side line at %s has no PR base"):format(commit)
      local error = { kind = "local_failed", op = "review.drift", detail = detail }
      return { path = path, commit = commit, drafts = 1, notes = 0, error = error }
    end
    eq({ refused("a.lua", C), refused("a.lua", C2), refused("b.lua", C), refused("b.lua", C2) }, s.effects.warn)
  end)

  it("property: a step says exactly the pairs unreadable, unwarned and with no read out, with their live items' counts", function()
    property(gen_history, function(ops)
      local said = {}
      play(ops, function(_, e, s)
        if s.stale then
          return
        end
        if e.kind == "load" or e.kind == "forget_unreadable" then
          said = {}
        end
        local expected = {}
        local reads = reads_of(s.holder)
        local function count(section, kind)
          for _, item in ipairs(live(section)) do
            local key = s.holder.kind == "loaded" and key_on(s.holder.span, item)
            local read = key and reads[word(key)]
            if read and read.kind == "unreadable" then
              local w = expected[pair(key)] or { path = key.path, commit = key.commit, drafts = 0, notes = 0 }
              w[kind] = w[kind] + 1
              expected[pair(key)] = w
            end
          end
        end
        if e.doc then
          count(e.doc.drafts, "drafts")
          count(e.doc.notes, "notes")
        end
        for id, w in pairs(expected) do
          local left, right = reads["LEFT " .. id] or {}, reads["RIGHT " .. id] or {}
          w.error = left.error or right.error
          if said[id] or left.kind == "reading" or right.kind == "reading" then
            expected[id] = nil
          end
        end
        local got = {}
        for _, w in ipairs(s.effects.warn) do
          truthy(w.drafts + w.notes >= 1, "never an empty warning")
          truthy(not said[pair(w)], "said once until a load or a forget")
          got[pair(w)], said[pair(w)] = w, true
        end
        eq(expected, got)
        eq(vim.tbl_count(said), vim.tbl_count(s.holder.warned or {}), "only a pair said is marked warned")
      end)
    end)
  end)
end)

-- placed --------------------------------------------------------------------------------------------------

describe("placements_machine.placed", function()
  it("a working-tree note stands on the tab's content, marked moved from the range it was first seen at", function()
    local seen, now = note("n", nil), note("n", nil)
    now.range = { first = 3, last = 4 }
    local first = first_ranges.capture(first_ranges.EMPTY, doc_of({}, { seen }))
    local doc = doc_of({ draft("d", "RIGHT", C), fx.file_draft("f") }, { now, note("at_commit", C) })
    local h = loaded(WORKTREE, doc)
    eq({
      drafts = { { kind = "file", draft = fx.file_draft("f") } },
      notes = { { kind = "lines", note = now, relocation = { kind = "drifted", range = now.range } } },
    }, placed(h, doc, first, { ["a.lua"] = { "x", "y", "line 1", "line 2" } }))
    eq({ kind = "outdated", cause = "changed" }, placed(h, doc, first, { ["a.lua"] = { "other" } }).notes[1].relocation)
    eq("drifted", placed(h, doc, first).notes[1].relocation.kind, "with no content it stands at its range")
    eq("anchored", placed(h, doc).notes[1].relocation.kind, "first seen where it is")
  end)

  it("raises for a holder with no span: no caller is ready before one", function()
    contract.raises_precondition("placed", placed, machine.EMPTY, NO_ITEMS)
  end)

  it("property: an item is placed as its key was read; left out while that key is absent or out, or it has no place", function()
    property(gen_history, function(ops)
      play(ops, function(_, e, s)
        if s.holder.kind == "unloaded" or not e.doc then
          return
        end
        local span, reads = s.holder.span, reads_of(s.holder)
        ---The items of a section that must be placed, each with where it must stand.
        local function expected(section)
          local out = {}
          for _, item in ipairs(live(section)) do
            local first = item.line or (item.range and item.range.first)
            local key = key_on(span, item)
            local read = key and reads[word(key)]
            if item.kind == "file" then
              out[#out + 1] = { item.id }
            elseif read and read.kind == "unreadable" then
              out[#out + 1] = { item.id, "unreadable" }
            elseif read and read.kind == "read" then
              local by = read.drift.new_len - read.drift.old_len
              out[#out + 1] = { item.id, by == 0 and "anchored" or "drifted", first + by }
            elseif not key and (span.kind ~= "worktree" or (item.rev and item.rev.kind == "worktree")) then
              out[#out + 1] = { item.id, "anchored", first }
            end
          end
          return out
        end
        local function got(list, field)
          return vim.tbl_map(function(p)
            local r = p.relocation
            return r and { p[field].id, r.cause or r.kind, r.range and r.range.first } or { p[field].id }
          end, list)
        end
        local items = placed(s.holder, e.doc)
        eq(expected(e.doc.drafts), got(items.drafts, "draft"))
        eq(expected(e.doc.notes), got(items.notes, "note"))
      end)
    end)
  end)
end)
