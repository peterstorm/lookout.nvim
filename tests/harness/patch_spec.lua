-- tests/support/patch.lua: the restore-however-the-body-ends contract other specs rely on.
local patch = require("support.patch")

describe("support.patch", function()
  it("undoes a field patch after a body that raises, then re-raises the very error value", function()
    local holder = { x = "old" }
    local boom = { reason = "a table error keeps its identity" }
    local seen
    local ok, e = pcall(patch.with_patched, patch.field(holder, "x", "new"), function()
      seen = holder.x
      error(boom)
    end)
    eq("new", seen, "the body ran patched")
    eq(false, ok)
    eq(true, rawequal(boom, e), "the same error value")
    eq("old", holder.x, "restored before the re-raise")
  end)

  it("keeps a string error unchanged: no position prefix added", function()
    local ok, e = pcall(patch.with_patched, patch.field({}, "k", 1), function()
      error("plain", 0)
    end)
    eq({ false, "plain" }, { ok, e })
  end)

  it("restores an absent field to absent", function()
    local holder = {}
    patch.with_patched(patch.field(holder, "k", 1), function()
      eq(1, holder.k)
    end)
    eq(nil, rawget(holder, "k"))
  end)

  it("answers every value the body answered, nil holes and trailing nils included", function()
    local function count(...)
      return select("#", ...), { ... }
    end
    local n, v = count(patch.with_patched(patch.field({}, "k", 1), function()
      return 1, nil, 3, nil
    end))
    eq(4, n)
    eq({ 1, nil, 3 }, v)
    eq(0, (count(patch.with_patched(patch.field({}, "k", 1), function() end))))
  end)

  it("edits a list in place and puts its old contents back in the same table", function()
    local list = { "a", "b", "c" }
    local inside
    patch.with_patched(patch.list_contents(list, { "z" }), function()
      inside = list
      eq({ "z" }, list)
    end)
    eq(true, rawequal(inside, list), "the same table throughout")
    eq({ "a", "b", "c" }, list)
    pcall(patch.with_patched, patch.list_contents(list, {}), function()
      error("x")
    end)
    eq({ "a", "b", "c" }, list, "restored after a raise")
  end)

  it("restoring runs the caller's undo however the body ends and re-raises the body's error", function()
    local undone = 0
    eq(7, patch.restoring(function()
      undone = undone + 1
    end, function()
      return 7
    end))
    local ok, e = pcall(patch.restoring, function()
      undone = undone + 1
    end, function()
      error("body", 0)
    end)
    eq({ false, "body", 2 }, { ok, e, undone })
  end)
end)
