-- core/mapping: where a PR hunk's old lines are in the buffer (FR-002, AD-6). Pure, over core/drift:
-- same/moved → exact, changed/gone → nearby (clamped into the buffer), a pure addition → insert.

local function R(first, last)
  return { first = first, last = last }
end

---A PR hunk over base lines first..last (a modification), or a pure addition after base line k.
local function change(base, first, last)
  return {
    old_start = first,
    old_count = last - first + 1,
    new_start = first,
    new_count = 1,
    old_lines = vim.list_slice(base, first, last),
    new_lines = { "pr" },
  }
end

local function addition(k)
  return { old_start = k, old_count = 0, new_start = k + 1, new_count = 1, old_lines = {}, new_lines = { "pr" } }
end

---Asserts fn(...) raises a precondition message naming map_hunk (not a Lua runtime error).
local function raises_precondition(fn, ...)
  local ok, e = pcall(fn, ...)
  truthy(not ok, "expected map_hunk to raise")
  local message = tostring(e)
  truthy(not message:find("attempt to", 1, true), "a Lua runtime error, not the precondition: " .. message)
  truthy(message:find("map_hunk", 1, true), "the message names map_hunk: " .. message)
end

---Lines over a small alphabet, so repeats are common and the diff has real choices to make.
local function random_lines(rand, min_len, max_len)
  local lines = {}
  for i = 1, rand(min_len, max_len) do
    lines[i] = ({ "a", "b", "end", "", "}" })[rand(1, 5)]
  end
  return lines
end

---A random local edit of base: lines kept, rewritten, deleted, with lines inserted between them; never
---empty, as a Neovim buffer always has a line.
local function random_edit(rand, base)
  local out = {}
  for _, line in ipairs(base) do
    local roll = rand(1, 10)
    if roll <= 6 then
      out[#out + 1] = line
    elseif roll <= 8 then
      out[#out + 1] = "local " .. rand(1, 3)
    end
    if rand(1, 6) == 1 then
      out[#out + 1] = "inserted"
    end
  end
  if #out == 0 then
    out[1] = ""
  end
  return out
end

---Every hunk shape over base: each modification range of up to 4 lines and each pure addition.
local function all_hunks(base)
  local hunks = {}
  for k = 0, #base do
    hunks[#hunks + 1] = addition(k)
  end
  for first = 1, #base do
    for last = first, math.min(#base, first + 3) do
      hunks[#hunks + 1] = change(base, first, last)
    end
  end
  return hunks
end

describe("map_hunk outcomes", function()
  it("lines the drift leaves alone map exact where they are now", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c", "d" }
    eq({ kind = "exact", range = R(2, 3) }, mapping.map_hunk(change(base, 2, 3), drift.identity(4)))
    local d = drift.compute(base, { "new", "a", "b", "c", "d" })
    eq({ kind = "exact", range = R(3, 4) }, mapping.map_hunk(change(base, 2, 3), d))
  end)

  it("a rewritten hunk maps nearby on its replacement region", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c", "d" }
    local d = drift.compute(base, { "a", "B1", "B2", "c", "d" })
    eq({ kind = "nearby", range = R(2, 4) }, mapping.map_hunk(change(base, 2, 3), d))
  end)

  it("a hunk deleted locally maps nearby on the line its lines followed", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c", "d" }
    local d = drift.compute(base, { "a", "d" })
    eq({ kind = "nearby", range = R(1, 1) }, mapping.map_hunk(change(base, 2, 3), d))
  end)

  it("a hunk deleted at the top clamps nearby onto the buffer's first line", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c" }
    local d = drift.compute(base, { "c" })
    eq({ kind = "nearby", range = R(1, 1) }, mapping.map_hunk(change(base, 1, 2), d))
  end)

  it("a pure addition marks the line it follows, wherever that line is now", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c" }
    local d = drift.compute(base, { "x", "a", "b", "y", "c" })
    eq({ kind = "insert", after = 0 }, mapping.map_hunk(addition(0), d))
    eq({ kind = "insert", after = 3 }, mapping.map_hunk(addition(2), d), "after b, before the local insert")
    eq({ kind = "insert", after = 5 }, mapping.map_hunk(addition(3), d))
  end)

  it("a pure addition after a rewritten line follows the whole replacement", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local d = drift.compute({ "a", "b", "c" }, { "a", "B1", "B2", "c" })
    eq({ kind = "insert", after = 3 }, mapping.map_hunk(addition(2), d))
  end)

  it("a pure addition after a deleted line follows the line the deletion followed", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local d = drift.compute({ "a", "b", "c" }, { "a", "c" })
    eq({ kind = "insert", after = 1 }, mapping.map_hunk(addition(2), d))
    eq({ kind = "insert", after = 0 }, mapping.map_hunk(addition(1), drift.compute({ "a", "b" }, { "b" })))
  end)

  it("answers a fresh value: changing the hunk afterwards leaves the mapping alone", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c" }
    local h = change(base, 2, 2)
    local m = mapping.map_hunk(h, drift.identity(3))
    h.old_start = 3
    eq({ kind = "exact", range = R(2, 2) }, m)
  end)
end)

describe("map_hunk preconditions", function()
  it("raises for a drift onto an empty buffer", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    raises_precondition(mapping.map_hunk, change({ "a" }, 1, 1), drift.compute({ "a" }, {}))
    raises_precondition(mapping.map_hunk, addition(0), drift.compute({ "a" }, {}))
  end)

  it("raises for a hunk whose old lines run past the drift's old side", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "a", "b", "c" }
    eq({ kind = "exact", range = R(2, 3) }, mapping.map_hunk(change(base, 2, 3), drift.identity(3)))
    raises_precondition(mapping.map_hunk, change(base, 2, 3), drift.identity(2))
    eq({ kind = "insert", after = 3 }, mapping.map_hunk(addition(3), drift.identity(3)))
    raises_precondition(mapping.map_hunk, addition(4), drift.identity(3))
    raises_precondition(mapping.map_hunk, addition(-1), drift.identity(3))
  end)

  it("raises for a modification that starts above the first line", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local h = { old_start = 0, old_count = 1, new_start = 1, new_count = 1, old_lines = { "a" }, new_lines = { "x" } }
    raises_precondition(mapping.map_hunk, h, drift.identity(3))
  end)
end)

describe("map_hunk laws", function()
  it("an exact range holds the hunk's old lines verbatim in the buffer", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local exact = 0
    property(function(rand)
      local base = random_lines(rand, 1, 14)
      return { base = base, buffer = random_edit(rand, base) }
    end, function(c)
      local d = drift.compute(c.base, c.buffer)
      for _, h in ipairs(all_hunks(c.base)) do
        local m = mapping.map_hunk(h, d)
        if m.kind == "exact" then
          exact = exact + 1
          eq(h.old_lines, vim.list_slice(c.buffer, m.range.first, m.range.last), vim.inspect({ h = h, m = m }))
        end
      end
    end)
    truthy(exact > 0, "no generated hunk mapped exact")
  end)

  it("every mapping lies inside the buffer, and an addition after a surviving line marks that line", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local seen = {}
    property(function(rand)
      local base = random_lines(rand, 0, 14)
      return { base = base, buffer = random_edit(rand, base) }
    end, function(c)
      local d, len = drift.compute(c.base, c.buffer), #c.buffer
      for _, h in ipairs(all_hunks(c.base)) do
        local m = mapping.map_hunk(h, d)
        local where = vim.inspect({ h = h, m = m })
        seen[m.kind] = true
        eq(h.old_count == 0, m.kind == "insert", "insert iff a pure addition: " .. where)
        if m.kind == "insert" then
          truthy(m.after >= 0 and m.after <= len, "insert outside the buffer: " .. where)
          local t = h.old_start > 0 and drift.translate_line(d, h.old_start)
          if t and (t.kind == "same" or t.kind == "moved") then
            eq(c.base[h.old_start], c.buffer[m.after], "marks the line it follows: " .. where)
          end
        else
          truthy(1 <= m.range.first and m.range.first <= m.range.last and m.range.last <= len, "outside: " .. where)
        end
      end
    end)
    eq({ exact = true, insert = true, nearby = true }, seen)
  end)
end)
