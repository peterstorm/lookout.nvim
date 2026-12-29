-- orchestrator/review_record (AD-20, ADR-0020): a tab's reviewed head, read, and recorded once per loaded head.
-- Over a Reviewed whose answers this spec gives, and the tab as a plain value.

local W = require("orchestrator.support.review_world")
local flows = require("orchestrator.support.flows")
local review_core = require("lookout.core.review")

local ok, err, sha, HEAD, C1, C2 = W.ok, W.err, W.sha, W.HEAD, W.C1, W.C2
local pr_target = W.pr_target

local FAILED = { kind = "local_failed", op = "update_ref", detail = "cannot lock ref" }
local BEHIND = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }

---A tab with `ref` read (nil: unread) and its recorder. `t.records` lists the records asked for; one is answered by
---`t.answer`, or held while that is nil, for `t.release(r)`.
local function tab(ref, target)
  local t = { open = true, records = {}, errors = {}, logged = {}, redraws = 0, answer = ok({ moved = true }), read = ok({ kind = "none" }) }
  t.review = review_core.new(target or pr_target(), {})
  if ref then
    t.review = review_core.with_ref(t.review, ref)
  end
  local reviewed = {}
  function reviewed:read(pr, head, cb)
    t.asked = { pr, head }
    cb(t.read)
  end
  function reviewed:record(pr, head, old, cb)
    t.records[#t.records + 1] = { pr = pr, head = head, old = old }
    t.release = cb
    if t.answer then
      cb(t.answer)
    end
  end
  t.recorder = require("lookout.orchestrator.review_record").new(reviewed, {
    live = function()
      return t.open
    end,
    open = function()
      return t.open
    end,
    review = function()
      return t.review
    end,
    take = function(review)
      t.review = review
    end,
    redraw = function()
      t.redraws = t.redraws + 1
    end,
    report = function(e)
      t.errors[#t.errors + 1] = e
    end,
    log = function(line)
      t.logged[#t.logged + 1] = line
    end,
  })
  return t
end

describe("review_record: note", function()
  it("records the loaded head over what the ref held, once", function()
    for old, ref in pairs({ none = { kind = "none" }, [C1] = BEHIND }) do
      local t = tab(ref)
      t.recorder.note()
      t.recorder.note()
      eq({ { pr = 142, head = HEAD, old = old ~= "none" and old or nil } }, t.records)
    end
  end)

  it("records nothing at a head the ref is at, nor for a target that tracks none", function()
    for _, t in ipairs({ tab({ kind = "at_head" }), tab(nil, pr_target(W.MERGED)) }) do
      t.recorder.note()
      t.open = false
      t.recorder.note()
      eq({}, t.records)
    end
  end)

  it("a lost compare-and-swap is an answer: nothing is recorded again at that head, nothing is said", function()
    local t = tab(BEHIND)
    t.answer = ok({ moved = false, now = C2 })
    t.recorder.note()
    t.recorder.note()
    eq({ 1, {} }, { #t.records, t.errors })
  end)

  it("a record that failed is made again by the next review work", function()
    local t = tab({ kind = "none" })
    t.answer = err(FAILED)
    t.recorder.note()
    t.answer = ok({ moved = true })
    t.recorder.note()
    t.recorder.note()
    eq({ 2, {} }, { #t.records, t.errors }, "Reviewed passes the failure to background itself")
  end)

  it("a head loaded while the last one's record is out is recorded of its own", function()
    local t, NEW = tab({ kind = "none" }), sha(0x77)
    t.answer = nil
    t.recorder.note()
    local first = t.release
    t.review = review_core.with_ref(review_core.new(pr_target(nil, { head_oid = NEW }), {}), { kind = "none" })
    first(ok({ moved = true }))
    eq(true, review_core.should_record(t.review), "the answer was the last head's")
    t.recorder.note()
    eq({ HEAD, NEW }, { t.records[1].head, t.records[2].head })
  end)

  it("reads a ref still unread first, and redraws for its ↻ line; one that cannot be read is said and nothing recorded", function()
    local t = tab(nil)
    t.read = err(FAILED)
    t.recorder.note()
    eq({ {}, { FAILED } }, { t.records, t.errors })
    t.read = ok(BEHIND)
    t.recorder.note()
    eq({ 142, HEAD }, t.asked)
    eq({ { pr = 142, head = HEAD, old = C1 } }, t.records)
    eq({ 2, 1 }, { t.redraws, #t.errors })
  end)

  it("after the tab closed records without drawing, but not over a ref it never read", function()
    local t = tab({ kind = "none" })
    t.open = false
    t.recorder.note()
    eq({ { pr = 142, head = HEAD, old = nil } }, t.records)
    local unread = tab(nil)
    unread.open = false
    unread.recorder.note()
    eq({ {}, {} }, { unread.records, unread.errors })
    eq(0, t.redraws + unread.redraws)
  end)

  it("property: whatever work is noted and answered in between, one head has at most one record out and one that was answered", function()
    property(function(rand)
      local steps = {}
      for i = 1, rand(1, 15) do
        steps[i] = ({ "note", "note", "answered", "failed", "close" })[rand(1, 5)]
      end
      return steps
    end, function(steps)
      local t, out, moved = tab({ kind = "none" }), 0, 0
      t.answer = nil
      for _, step in ipairs(steps) do
        local before = #t.records
        if step == "note" then
          t.recorder.note()
          out = out + #t.records - before
        elseif step == "close" then
          t.open = false
          break
        elseif out > 0 then
          t.release(step == "answered" and ok({ moved = true }) or err(FAILED))
          out, moved = 0, moved + (step == "answered" and 1 or 0)
        end
        truthy(out <= 1 and moved <= 1 and out + moved <= 1, table.concat(steps, " "))
      end
    end)
  end)
end)

describe("review_record: read", function()
  it("takes the ref against the loaded head, unless it came too late", function()
    for _, gone in ipairs({ false, true }) do
      local t = tab(nil)
      t.read = ok(BEHIND)
      flows.answer(function()
        t.recorder.read(function()
          return gone
        end)
      end)
      eq(gone and "unread" or "behind", t.review.reviewed.ref.kind)
      eq({}, t.errors)
    end
  end)
end)

describe("review_record: a defect", function()
  it("in the record of an open tab is logged and surfaces, and unwinds into no one", function()
    local t = tab(BEHIND)
    t.review = setmetatable({}, {
      __index = function()
        error("the review broke")
      end,
    })
    local surfaced = require("support.defects").surfaced_by(t.recorder.note)
    require("support.defects").surfaced_once(surfaced, "the review broke")
    eq(surfaced, t.logged)
  end)
end)
