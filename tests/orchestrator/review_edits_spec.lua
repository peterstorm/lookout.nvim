-- orchestrator/review_edits: a file's edits are taken one after another, the last of those made meanwhile next.

local async = require("lookout.async")
local review_edits = require("lookout.orchestrator.review_edits")

local function live()
  return true
end

describe("review_edits", function()
  ---The queue over a `take` that waits until `answer(path)`; `taken` lists what it was given.
  local function queue()
    local q = { taken = {}, out = {} }
    q.edited = review_edits.new(live, function(snap)
      q.taken[#q.taken + 1] = snap
      async.await(function(cb)
        assert(not q.out[snap.path], "two edits of one file at once")
        q.out[snap.path] = cb
      end)
    end)
    function q.answer(path)
      local cb = q.out[path]
      q.out[path] = nil
      cb({ ok = true })
    end
    return q
  end

  it("property: a file's edits never overlap, each is taken in the order made, and the last made is taken last", function()
    property(function(rand)
      local steps = {}
      for i = 1, rand(1, 20) do
        steps[i] = { answer = rand(1, 3) == 1, path = ({ "a", "b" })[rand(1, 2)], n = i }
      end
      return steps
    end, function(steps)
      local q, last = queue(), {}
      for _, step in ipairs(steps) do
        if not step.answer then
          last[step.path] = step.n
          q.edited({ path = step.path, n = step.n })
        elseif q.out[step.path] then
          q.answer(step.path)
        end
      end
      for path in pairs(last) do
        while q.out[path] do
          q.answer(path)
        end
      end
      local at = {}
      for _, snap in ipairs(q.taken) do
        truthy(snap.n > (at[snap.path] or 0), "an earlier edit taken after a later one")
        at[snap.path] = snap.n
      end
      eq(last, at)
    end)
  end)

  it("an edit that raises lets the next one of its file be taken, and surfaces", function()
    local surfaced, taken = {}, 0
    local edited = review_edits.new(live, function()
      taken = taken + 1
      error("cannot be taken")
    end)
    require("support.patch").restoring(function() end, function()
      local real = async.surface
      async.surface = function(msg)
        surfaced[#surfaced + 1] = msg
      end
      local done, why = pcall(function()
        edited({ path = "a" })
        edited({ path = "a" })
      end)
      async.surface = real
      truthy(done, why)
    end)
    eq({ 2, 2 }, { taken, #surfaced })
  end)

  it("takes no edit of a closed tab", function()
    review_edits.new(function()
      return false
    end, function()
      error("taken")
    end)({ path = "a" })
  end)
end)
