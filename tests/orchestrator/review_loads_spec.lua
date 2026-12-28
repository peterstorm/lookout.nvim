-- orchestrator/review_loads: which load of a review tab wins, whatever order their reads are answered in.

local review_loads = require("lookout.orchestrator.review_loads")

local FULL, NARROWED = { kind = "full" }, { kind = "narrowed", sha = ("a"):rep(40) }

describe("review_loads", function()
  it("property: a load is the latest until a later one of its kind starts, and a target's ends the views before it", function()
    local KINDS = { "target", "view", "pane" }
    property(function(rand)
      local starts = {}
      for i = 1, rand(1, 12) do
        starts[i] = KINDS[rand(1, #KINDS)]
      end
      return starts
    end, function(starts)
      local loads, latest = review_loads.new(), {}
      for i, kind in ipairs(starts) do
        latest[i] = kind == "view" and loads:view(NARROWED) or loads[kind](loads)
      end
      for i, kind in ipairs(starts) do
        local overtaken = false
        for j = i + 1, #starts do
          overtaken = overtaken or starts[j] == kind or (kind == "view" and starts[j] == "target")
        end
        eq(not overtaken, latest[i](), ("%s at %d of %s"):format(kind, i, table.concat(starts, ",")))
      end
    end)
  end)

  it("the view asked for is loading until it is read, or the target is read again", function()
    local loads = review_loads.new()
    eq(nil, loads:loading())
    loads:view(NARROWED)
    eq(NARROWED, loads:loading())
    loads:view(FULL)
    eq(FULL, loads:loading())
    loads:view_read()
    eq(nil, loads:loading())
    loads:view(NARROWED)
    loads:target()
    eq(nil, loads:loading())
  end)

  it("the file being read for the pane is the claim's, until it is read or a later claim is made", function()
    local loads = review_loads.new()
    loads:pane()
    eq(nil, loads:file(), "a claim reads no file yet")
    loads:reading_file({ path = "a.lua", line = 3 })
    eq({ path = "a.lua", line = 3 }, loads:file())
    loads:file_read()
    eq(nil, loads:file())
    loads:reading_file({ path = "a.lua" })
    loads:target()
    loads:view(FULL)
    eq({ path = "a.lua" }, loads:file(), "the pane is not the target's or the view's")
    loads:pane()
    eq(nil, loads:file())
  end)

  it("of two asks the later wins, whichever ends last; what was taken can be taken for again", function()
    local loads = review_loads.new()
    local first, second = loads:ask(), loads:ask()
    eq({ true, false }, { loads:take(second), loads:take(first) })
    eq({ second, true }, { loads:taken(), loads:take(loads:taken()) })
    eq(true, loads:take(loads:ask()))
    local in_order = review_loads.new()
    local a, b = in_order:ask(), in_order:ask()
    eq({ true, true }, { in_order:take(a), in_order:take(b) })
  end)
end)
