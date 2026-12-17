-- core/anchor: the lines a draft, note or viewed mark is attached to, and where they are after a drift
-- (FR-053, AD-6). Pure, over core/drift: same → anchored, moved → drifted, changed/gone → outdated.

local function R(first, last)
  return { first = first, last = last }
end

local raises_precondition = require("core.support.contract").raises_precondition

---Random lines over a small alphabet (repeats are common, so the diff has real choices to make) and
---random edits of them: support.gen.
local gen = require("support.gen")

describe("capture", function()
  it("holds the range and the code on it", function()
    local anchor = require("lookout.core.anchor")
    eq({ range = R(2, 3), snapshot = { "b", "c" } }, anchor.capture({ "a", "b", "c", "d" }, R(2, 3)))
    eq({ range = R(1, 1), snapshot = { "a" } }, anchor.capture({ "a" }, R(1, 1)))
  end)

  it("copies what it is given: later changes to the lines or the range leave the anchor alone", function()
    local anchor = require("lookout.core.anchor")
    local lines, range = { "a", "b", "c" }, R(1, 2)
    local a = anchor.capture(lines, range)
    lines[1], range.last = "changed", 3
    eq({ range = R(1, 2), snapshot = { "a", "b" } }, a)
  end)

  it("raises for a range outside the lines", function()
    local anchor = require("lookout.core.anchor")
    local lines = { "a", "b", "c" }
    raises_precondition("capture", anchor.capture, lines, R(0, 1))
    raises_precondition("capture", anchor.capture, lines, R(3, 4))
    raises_precondition("capture", anchor.capture, lines, R(3, 2))
    raises_precondition("capture", anchor.capture, {}, R(1, 1))
  end)
end)

describe("relocate", function()
  it("an untouched anchor in place stays anchored", function()
    local anchor = require("lookout.core.anchor")
    local drift = require("lookout.core.drift")
    local old = { "a", "b", "c", "d" }
    local a = anchor.capture(old, R(2, 3))
    eq({ kind = "anchored", range = R(2, 3) }, anchor.relocate(a, drift.identity(4)))
    eq({ kind = "anchored", range = R(2, 3) }, anchor.relocate(a, drift.compute(old, { "a", "b", "c", "x", "d" })))
  end)

  it("an anchor whose lines moved drifts with them", function()
    local anchor = require("lookout.core.anchor")
    local drift = require("lookout.core.drift")
    local old = { "a", "b", "c", "d" }
    local a = anchor.capture(old, R(2, 3))
    eq({ kind = "drifted", range = R(4, 5) }, anchor.relocate(a, drift.compute(old, { "x", "y", "a", "b", "c", "d" })))
    eq({ kind = "drifted", range = R(1, 2) }, anchor.relocate(a, drift.compute(old, { "b", "c", "d" })))
  end)

  it("an anchor with an edited, deleted or split line is outdated", function()
    local anchor = require("lookout.core.anchor")
    local drift = require("lookout.core.drift")
    local old = { "a", "b", "c", "d" }
    local a = anchor.capture(old, R(2, 3))
    eq({ kind = "outdated" }, anchor.relocate(a, drift.compute(old, { "a", "B", "c", "d" })), "edited")
    eq({ kind = "outdated" }, anchor.relocate(a, drift.compute(old, { "a", "c", "d" })), "one line deleted")
    eq({ kind = "outdated" }, anchor.relocate(a, drift.compute(old, { "a", "d" })), "every line deleted")
    eq({ kind = "outdated" }, anchor.relocate(a, drift.compute(old, { "a", "b", "x", "c", "d" })), "split")
  end)

  it("raises for an anchor past the drift's old side", function()
    local anchor = require("lookout.core.anchor")
    local drift = require("lookout.core.drift")
    local a = anchor.capture({ "a", "b", "c" }, R(2, 3))
    eq({ kind = "anchored", range = R(2, 3) }, anchor.relocate(a, drift.identity(3)))
    raises_precondition("relocate", anchor.relocate, a, drift.identity(2))
  end)

  it("a placed anchor finds its snapshot on the new lines, and the identity drift never moves it", function()
    local anchor = require("lookout.core.anchor")
    local drift = require("lookout.core.drift")
    local seen = {}
    property(function(rand)
      local old = gen.random_lines(rand, { min = 1, max = 14 })
      local first = rand(1, #old)
      return { old = old, new = gen.random_edit(rand, old), range = R(first, rand(first, math.min(#old, first + 4))) }
    end, function(c)
      local a = anchor.capture(c.old, c.range)
      eq({ kind = "anchored", range = c.range }, anchor.relocate(a, drift.identity(#c.old)))
      local got = anchor.relocate(a, drift.compute(c.old, c.new))
      seen[got.kind] = true
      if got.kind ~= "outdated" then
        eq(a.snapshot, vim.list_slice(c.new, got.range.first, got.range.last), vim.inspect(got))
        eq(got.kind == "anchored", vim.deep_equal(got.range, c.range), "anchored iff in place: " .. vim.inspect(got))
      end
    end)
    eq({ anchored = true, drifted = true, outdated = true }, seen)
  end)
end)
