-- CT-1 acceptance: line mapping laws (FR-002; decides SC-001). Frozen after Wave 1.
--
-- Entry point lookout.core.mapping (map_hunk), over lookout.core.drift (compute, identity, compose)
-- and lookout.core.placement (capture, relocate); types in lua/lookout/types/mapping.lua. Modules are
-- required inside each `it`, so a missing module fails the testcase, not collection.
--
-- Properties are seeded through LOOKOUT_SEED (`property`, tests/run.lua). The oracle is the edit
-- script a case is built from, never the drift: on a file of distinct lines, which base lines a local
-- edit touched has one answer, whatever diff algorithm core/drift.lua uses.

-- Generators (pure; `rand` is the seeded source `property` hands in) ------------------------------

---Lines drawn from a small alphabet, so files repeat lines the way code does.
local ALPHABET = { "", "end", "}", "return x", "local x = 1" }

local function repeated_lines(rand, count)
  local lines = {}
  for i = 1, count do
    lines[i] = ALPHABET[rand(1, #ALPHABET)]
  end
  return lines
end

local function distinct_lines(count)
  local lines = {}
  for i = 1, count do
    lines[i] = "base " .. i
  end
  return lines
end

---A source of new lines: distinct ones carry a prefix and a counter; repeated ones come from ALPHABET.
local function fresh_source(rand, prefix)
  if prefix == nil then
    return function()
      return ALPHABET[rand(1, #ALPHABET)]
    end
  end
  local made = 0
  return function()
    made = made + 1
    return prefix .. made
  end
end

---A local edit of an n-line file: per base line keep | modify | delete; per gap g (0 = above line 1,
---g = after line g) how many lines are inserted there. `density` is the percentage of edited places.
local function random_edit(rand, n, density)
  local fates, inserts = {}, {}
  for i = 1, n do
    local r = rand(1, 100)
    fates[i] = r <= density / 2 and "modify" or r <= density and "delete" or "keep"
  end
  for g = 0, n do
    inserts[g] = rand(1, 100) <= density / 3 and rand(1, 2) or 0
  end
  return { fates = fates, inserts = inserts }
end

---A Neovim buffer always has a line: an edit that would delete everything inserts one at the top,
---recorded in the edit so the oracle sees it.
local function keep_a_line(base, edit)
  for i = 1, #base do
    if edit.fates[i] ~= "delete" then
      return
    end
  end
  for g = 0, #base do
    if edit.inserts[g] > 0 then
      return
    end
  end
  edit.inserts[0] = 1
end

---The buffer an edit makes of base; pos[i], the buffer line of each kept base line; and added[g], the
---buffer lines inserted into gap g.
local function apply_edit(base, edit, fresh)
  keep_a_line(base, edit)
  local out, pos, added = {}, {}, {}
  local function insert(g)
    added[g] = {}
    for _ = 1, edit.inserts[g] do
      out[#out + 1] = fresh()
      table.insert(added[g], #out)
    end
  end
  insert(0)
  for i, line in ipairs(base) do
    if edit.fates[i] == "keep" then
      out[#out + 1] = line
      pos[i] = #out
    elseif edit.fates[i] == "modify" then
      out[#out + 1] = fresh()
    end
    insert(i)
  end
  return out, pos, added
end

---Leaves base lines first..last and the gaps between them alone.
local function spare(edit, first, last)
  for i = first, last do
    edit.fates[i] = "keep"
  end
  for g = first, last - 1 do
    edit.inserts[g] = 0
  end
end

---Whether an edit touched base lines first..last: one of them modified or deleted, or lines inserted
---between two of them.
local function range_touched(edit, first, last)
  for i = first, last do
    if edit.fates[i] ~= "keep" then
      return true
    end
  end
  for g = first, last - 1 do
    if edit.inserts[g] > 0 then
      return true
    end
  end
  return false
end

---Whether an edit touched the place of a PR addition after base line k: line k itself, or lines
---inserted into the same gap.
local function insertion_touched(edit, k)
  return (k >= 1 and edit.fates[k] ~= "keep") or edit.inserts[k] > 0
end

---PR hunks over base, as git's -U0 diff writes them: in order, at least one unchanged base line
---between two hunks. Shapes: modification, pure deletion (new_count 0), pure addition (old_count 0)
---at the top, in the middle and after the last line.
local function pr_hunks(rand, base)
  local n, hunks, shift, made = #base, {}, 0, 0
  local function new_lines(count)
    local lines = {}
    for j = 1, count do
      made = made + 1
      lines[j] = "pr " .. made
    end
    return lines
  end
  local free = 0 -- the lowest base line a pure addition may follow; a modification starts after it
  while free <= n and rand(1, 100) <= 85 do
    local k = free + rand(0, 3)
    if k > n then
      break
    end
    if k == n or rand(1, 100) <= 30 then
      local added = new_lines(rand(1, 3))
      hunks[#hunks + 1] = {
        old_start = k,
        old_count = 0,
        new_start = k + shift + 1,
        new_count = #added,
        old_lines = {},
        new_lines = added,
      }
      shift = shift + #added
      free = k + 1
    else
      local s = k + 1
      local count = rand(1, math.min(4, n - k))
      local added = new_lines(rand(0, 3))
      hunks[#hunks + 1] = {
        old_start = s,
        old_count = count,
        new_start = #added > 0 and s + shift or s + shift - 1,
        new_count = #added,
        old_lines = vim.list_slice(base, s, s + count - 1),
        new_lines = added,
      }
      shift = shift + #added - count
      free = s + count
    end
  end
  return hunks
end

local function hunk_range(h)
  return { first = h.old_start, last = h.old_start + h.old_count - 1 }
end

local function random_range(rand, n, max_len)
  local first = rand(1, n)
  return { first = first, last = rand(first, math.min(n, first + max_len - 1)) }
end

---A base file (repeated or distinct lines), the PR's hunks on it, a local edit and the buffer it makes.
local function overlay_case(rand, opts)
  local n = rand(opts.min_len, opts.max_len)
  local distinct = opts.distinct or rand(1, 2) == 1
  local base = distinct and distinct_lines(n) or repeated_lines(rand, n)
  local edit = random_edit(rand, n, rand(0, opts.max_density))
  local buffer, pos = apply_edit(base, edit, fresh_source(rand, distinct and "local " or nil))
  return { base = base, hunks = pr_hunks(rand, base), edit = edit, buffer = buffer, pos = pos }
end

local function inside(range, len)
  return range.first >= 1 and range.first <= range.last and range.last <= len
end

local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

local function seen(counts, key)
  counts[key] = (counts[key] or 0) + 1
end

---Fails unless every listed outcome occurred: a law that never met its case proves nothing.
local function assert_met(counts, keys)
  for _, key in ipairs(keys) do
    truthy((counts[key] or 0) > 0, ("no generated case was %q: %s"):format(key, vim.inspect(counts)))
  end
end

-- Laws (SC-001 and FR-002) -------------------------------------------------------------------------

describe("line mapping laws", function()
  it("FR-002: with no drift every hunk maps exact to its own range and every anchor stays anchored (SC-001)", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local placement = require("lookout.core.placement")
    property(function(rand)
      local case = overlay_case(rand, { min_len = 1, max_len = 40, max_density = 0 })
      case.anchor_range = random_range(rand, #case.base, 6)
      return case
    end, function(c)
      local n = #c.base
      for _, d in ipairs({ drift.identity(n), drift.compute(c.base, c.base) }) do
        for _, h in ipairs(c.hunks) do
          local want = h.old_count == 0 and { kind = "insert", after = h.old_start }
            or { kind = "exact", range = hunk_range(h) }
          eq(want, mapping.map_hunk(h, d), "hunk " .. vim.inspect(h))
        end
        eq({ kind = "anchored", range = c.anchor_range }, placement.relocate(placement.capture(c.base, c.anchor_range), d))
      end
    end)
  end)

  it("FR-002: mapped ranges stay inside the buffer and keep their order (SC-001)", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local counts = {}
    property(function(rand)
      return overlay_case(rand, { min_len = 0, max_len = 40, max_density = 70 })
    end, function(c)
      local d, len = drift.compute(c.base, c.buffer), #c.buffer
      local last_range, last_exact, last_after
      for i, h in ipairs(c.hunks) do
        local m = mapping.map_hunk(h, d)
        local where = ("hunk %d %s → %s"):format(i, vim.inspect(h), vim.inspect(m))
        seen(counts, m.kind)
        if m.kind == "insert" then
          truthy(m.after >= 0 and m.after <= len, "insert outside the buffer: " .. where)
          truthy(last_after == nil or last_after <= m.after, "inserts out of order: " .. where)
          last_after = m.after
        else
          truthy(inside(m.range, len), "range outside the buffer: " .. where)
          if last_range then
            truthy(last_range.first <= m.range.first and last_range.last <= m.range.last, "ranges out of order: " .. where)
          end
          if m.kind == "exact" and last_exact then
            truthy(last_exact.last < m.range.first, "exact ranges overlap: " .. where)
          end
          last_range = m.range
          last_exact = m.kind == "exact" and m.range or last_exact
        end
      end
    end)
    assert_met(counts, { "exact", "nearby", "insert" })
  end)

  it("FR-002: a hunk no local change touches maps exact on its own lines (SC-001)", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local counts = {}
    property(function(rand)
      return overlay_case(rand, { min_len = 1, max_len = 40, max_density = 25, distinct = true })
    end, function(c)
      local d = drift.compute(c.base, c.buffer)
      for _, h in ipairs(c.hunks) do
        local m = mapping.map_hunk(h, d)
        if h.old_count == 0 and not insertion_touched(c.edit, h.old_start) then
          seen(counts, "untouched insert")
          eq({ kind = "insert", after = h.old_start == 0 and 0 or c.pos[h.old_start] }, m, "hunk " .. vim.inspect(h))
        elseif h.old_count > 0 and not range_touched(c.edit, h.old_start, h.old_start + h.old_count - 1) then
          seen(counts, "untouched range")
          local want = { first = c.pos[h.old_start], last = c.pos[h.old_start + h.old_count - 1] }
          eq({ kind = "exact", range = want }, m, "hunk " .. vim.inspect(h))
          eq(h.old_lines, vim.list_slice(c.buffer, want.first, want.last), "the exact range holds the PR's old lines")
        end
      end
    end)
    assert_met(counts, { "untouched insert", "untouched range" })
  end)

  it("FR-002: an edited line inside a hunk's range never yields exact", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    property(function(rand)
      local n = rand(1, 40)
      local base = distinct_lines(n)
      local hunks = vim.tbl_filter(function(h)
        return h.old_count > 0
      end, pr_hunks(rand, base))
      if #hunks == 0 then
        hunks = { { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { base[1] }, new_lines = { "pr 1" } } }
      end
      local target = hunks[rand(1, #hunks)]
      local edit = random_edit(rand, n, rand(0, 30))
      local line = rand(target.old_start, target.old_start + target.old_count - 1)
      edit.fates[line] = rand(1, 2) == 1 and "modify" or "delete"
      local buffer = apply_edit(base, edit, fresh_source(rand, "local "))
      return { base = base, hunks = hunks, target = target, edited = line, edit = edit, buffer = buffer }
    end, function(c)
      local d = drift.compute(c.base, c.buffer)
      for _, h in ipairs(c.hunks) do
        if range_touched(c.edit, h.old_start, h.old_start + h.old_count - 1) then
          local m = mapping.map_hunk(h, d)
          eq("nearby", m.kind, ("hunk %s with an edited line → %s"):format(vim.inspect(h), vim.inspect(m)))
        end
      end
    end)
  end)

  it("FR-002: a hunk maps insert exactly when it is a pure addition, and each outcome carries only its own fields", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local fields = { exact = { "kind", "range" }, nearby = { "kind", "range" }, insert = { "after", "kind" } }
    property(function(rand)
      return overlay_case(rand, { min_len = 0, max_len = 40, max_density = 60 })
    end, function(c)
      local d = drift.compute(c.base, c.buffer)
      for _, h in ipairs(c.hunks) do
        local m = mapping.map_hunk(h, d)
        local where = ("hunk %s → %s"):format(vim.inspect(h), vim.inspect(m))
        truthy(fields[m.kind], "not one of exact, nearby, insert: " .. where)
        eq(h.old_count == 0, m.kind == "insert", "insert iff old_count is 0: " .. where)
        eq(fields[m.kind], sorted_keys(m), "fields of " .. where)
        if m.range then
          eq({ "first", "last" }, sorted_keys(m.range), "range fields of " .. where)
        end
      end
    end)
  end)

  it("FR-002: an anchor with any changed line is outdated, never re-placed; an untouched one follows its lines", function()
    local drift = require("lookout.core.drift")
    local placement = require("lookout.core.placement")
    local counts = {}
    property(function(rand)
      local n = rand(1, 30)
      local base = distinct_lines(n)
      local range = random_range(rand, n, 5)
      local edit = random_edit(rand, n, rand(0, 30))
      if rand(1, 2) == 1 then
        local interior = range.last > range.first and rand(1, 3) == 1
        if interior then
          edit.inserts[rand(range.first, range.last - 1)] = 1
        else
          edit.fates[rand(range.first, range.last)] = rand(1, 2) == 1 and "modify" or "delete"
        end
      end
      local buffer, pos = apply_edit(base, edit, fresh_source(rand, "local "))
      return { base = base, range = range, edit = edit, buffer = buffer, pos = pos }
    end, function(c)
      local got = placement.relocate(placement.capture(c.base, c.range), drift.compute(c.base, c.buffer))
      if range_touched(c.edit, c.range.first, c.range.last) then
        seen(counts, "outdated")
        eq({ kind = "outdated", cause = "changed" }, got)
      else
        local want = { first = c.pos[c.range.first], last = c.pos[c.range.last] }
        local kind = vim.deep_equal(want, c.range) and "anchored" or "drifted"
        seen(counts, kind)
        eq({ kind = kind, range = want }, got)
        eq(vim.list_slice(c.base, c.range.first, c.range.last), vim.list_slice(c.buffer, want.first, want.last))
      end
    end)
    assert_met(counts, { "outdated", "anchored", "drifted" })
  end)

  it("FR-002: relocating an anchor through drift A then B equals relocating it through compose(A, B) (SC-001)", function()
    local drift = require("lookout.core.drift")
    local placement = require("lookout.core.placement")
    local counts = {}
    -- Scenarios: "random" edits; B "inserts inside" the anchor's lines A left alone; A inserts inside
    -- and B "removes A's insert", which compose must still count as a change.
    property(function(rand)
      local distinct = rand(1, 2) == 1
      local n = rand(1, 30)
      local x = distinct and distinct_lines(n) or repeated_lines(rand, n)
      local fresh = fresh_source(rand, distinct and "local " or nil)
      local range = random_range(rand, n, 6)
      local scenarios = { "random", "inserts inside", "removes A's insert" }
      local scenario = range.last > range.first and scenarios[rand(1, 3)] or "random"
      local ea = random_edit(rand, n, rand(1, 4) == 1 and 0 or rand(1, 40))
      local gap = scenario == "removes A's insert" and rand(range.first, range.last - 1) or nil
      if scenario ~= "random" then
        spare(ea, range.first, range.last)
      end
      if gap then
        ea.inserts[gap] = rand(1, 2)
      end
      local y, ypos, yadded = apply_edit(x, ea, fresh)
      local eb = random_edit(rand, #y, rand(1, 4) == 1 and 0 or rand(1, 40))
      if scenario ~= "random" then
        spare(eb, ypos[range.first], ypos[range.last])
      end
      if scenario == "inserts inside" then
        eb.inserts[rand(ypos[range.first], ypos[range.last] - 1)] = rand(1, 2)
      elseif gap then
        for _, line in ipairs(yadded[gap]) do
          eb.fates[line] = "delete"
        end
      end
      local z = apply_edit(y, eb, fresh)
      return { x = x, y = y, z = z, range = range, scenario = scenario }
    end, function(c)
      local a, b = drift.compute(c.x, c.y), drift.compute(c.y, c.z)
      local start = placement.capture(c.x, c.range)
      local step = placement.relocate(start, a)
      local through = step.kind == "outdated" and step or placement.relocate(placement.capture(c.y, step.range), b)
      local composed = placement.relocate(start, drift.compose(a, b))
      seen(counts, c.scenario)
      if through.kind == "outdated" then
        seen(counts, "outdated")
        eq({ kind = "outdated", cause = "changed" }, composed)
      else
        local kind = vim.deep_equal(through.range, c.range) and "anchored" or "drifted"
        seen(counts, kind)
        eq({ kind = kind, range = through.range }, composed)
      end
    end)
    assert_met(counts, { "outdated", "anchored", "drifted", "random", "inserts inside", "removes A's insert" })
  end)

  it("FR-002: compose keeps a gap whose inserted lines a later drift removed, so the anchor across it stays outdated", function()
    local drift = require("lookout.core.drift")
    local placement = require("lookout.core.placement")
    local x = { "one", "two", "three", "four" }
    local y = { "one", "two", "inserted", "three", "four" }
    local a, b = drift.compute(x, y), drift.compute(y, x)
    local start = placement.capture(x, { first = 2, last = 3 })
    eq({ kind = "outdated", cause = "changed" }, placement.relocate(start, a))
    eq({ kind = "outdated", cause = "changed" }, placement.relocate(start, drift.compose(a, b)))
    eq({ kind = "anchored", range = { first = 2, last = 3 } }, placement.relocate(start, drift.compute(x, x)))
  end)
end)

-- The three outcomes on one file ------------------------------------------------------------------

describe("mapping outcomes", function()
  it("FR-002: exact, nearby and insert are told apart on one buffer", function()
    local mapping = require("lookout.core.mapping")
    local drift = require("lookout.core.drift")
    local base = { "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8" }
    -- locally: a line added at the top and l6 rewritten
    local buffer = { "x", "l1", "l2", "l3", "l4", "l5", "y", "l7", "l8" }
    local d = drift.compute(base, buffer)
    local pr = {
      { old_start = 2, old_count = 2, new_start = 2, new_count = 1, old_lines = { "l2", "l3" }, new_lines = { "p1" } },
      { old_start = 4, old_count = 0, new_start = 4, new_count = 1, old_lines = {}, new_lines = { "p2" } },
      { old_start = 6, old_count = 1, new_start = 6, new_count = 1, old_lines = { "l6" }, new_lines = { "p3" } },
    }
    local got = vim.tbl_map(function(h)
      return mapping.map_hunk(h, d)
    end, pr)
    eq({
      { kind = "exact", range = { first = 3, last = 4 } }, -- the PR's l2..l3, one line lower
      { kind = "insert", after = 5 }, -- the PR's addition after l4, marked on l4
      { kind = "nearby", range = { first = 7, last = 7 } }, -- l6 rewritten: on its replacement
    }, got)
  end)
end)

-- Supported domain ---------------------------------------------------------------------------------
-- Each row is one testcase. Supported rows show the row's claim on a concrete input; unsupported rows
-- first show the function working on a valid neighbor, then that the input outside the domain raises
-- its precondition's message (a caller bug, never a silently wrong mark). The laws above generate:
--   no drift                          1 to 40 lines, repeated or distinct
--   bounds and order; insert iff      0 to 40 lines, repeated or distinct (an empty base included)
--   untouched; edited never exact     1 to 40 distinct lines
--   anchor outdated or following      1 to 30 distinct lines
--   relocation through A then B       1 to 30 lines, repeated or distinct
-- Distinct lines where the law needs which base lines an edit touched to have one answer.

---Asserts that fn(...) raises a message matching the Lua pattern `pattern`. A Lua runtime error
---("attempt to index a nil value", "bad argument #1 to ...") is a bug that happened to raise, not the
---precondition rejecting the input, so it fails.
local function raises(pattern, fn, ...)
  local ok, e = pcall(fn, ...)
  truthy(not ok, ("expected an error matching %q, got none"):format(pattern))
  local message = tostring(e)
  local runtime = message:find("attempt to", 1, true) or message:find("bad argument", 1, true)
  truthy(not runtime, "a Lua runtime error, not the precondition: " .. message)
  truthy(message:find(pattern), ("expected an error matching %q, got: %s"):format(pattern, message))
end

local DOMAIN = {
  {
    supported = true,
    input = "hunks on the first and the last line of the file",
    check = function(mapping, drift)
      local base = { "a", "b", "c", "d", "e" }
      local buffer = { "top", "a", "b", "c", "d", "e" }
      local first = { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "a" }, new_lines = { "A" } }
      local last = { old_start = 5, old_count = 1, new_start = 5, new_count = 1, old_lines = { "e" }, new_lines = { "E" } }
      local d = drift.compute(base, buffer)
      eq({ kind = "exact", range = { first = 2, last = 2 } }, mapping.map_hunk(first, d))
      eq({ kind = "exact", range = { first = 6, last = 6 } }, mapping.map_hunk(last, d))
    end,
  },
  {
    supported = true,
    input = "pure additions at the top and after the last line",
    check = function(mapping, drift)
      local base = { "a", "b", "c" }
      local top = { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "new" } }
      local tail = { old_start = 3, old_count = 0, new_start = 5, new_count = 1, old_lines = {}, new_lines = { "new" } }
      local d = drift.identity(#base)
      eq({ kind = "insert", after = 0 }, mapping.map_hunk(top, d))
      eq({ kind = "insert", after = 3 }, mapping.map_hunk(tail, d))
    end,
  },
  {
    supported = true,
    input = "a pure deletion hunk (new_count 0) maps like any change of its old lines",
    check = function(mapping, drift)
      local base = { "a", "b", "c", "d" }
      local h = { old_start = 2, old_count = 2, new_start = 1, new_count = 0, old_lines = { "b", "c" }, new_lines = {} }
      eq({ kind = "exact", range = { first = 2, last = 3 } }, mapping.map_hunk(h, drift.identity(#base)))
      local buffer = { "a", "b", "C", "d" } -- "c" rewritten
      local m = mapping.map_hunk(h, drift.compute(base, buffer))
      eq("nearby", m.kind, vim.inspect(m))
      truthy(m.range.first >= 2 and m.range.first <= 3 and m.range.last == 3, "nearby on the rewrite: " .. vim.inspect(m))
    end,
  },
  {
    supported = true,
    input = "an empty base (the PR adds the file)",
    check = function(mapping, drift)
      local buffer = { "written locally" }
      local h = { old_start = 0, old_count = 0, new_start = 1, new_count = 2, old_lines = {}, new_lines = { "x", "y" } }
      local m = mapping.map_hunk(h, drift.compute({}, buffer))
      eq("insert", m.kind)
      truthy(m.after >= 0 and m.after <= #buffer, "insert outside the buffer: " .. vim.inspect(m))
    end,
  },
  {
    supported = true,
    input = "a buffer emptied locally to its one blank line",
    check = function(mapping, drift)
      local base = { "a", "b", "c" }
      local buffer = { "" }
      local h = { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "b" }, new_lines = { "B" } }
      eq({ kind = "nearby", range = { first = 1, last = 1 } }, mapping.map_hunk(h, drift.compute(base, buffer)))
    end,
  },
  {
    supported = true,
    input = "repeated lines: with no drift a hunk among equal lines maps to its own range",
    check = function(mapping, drift)
      local base = { "end", "end", "end", "end" }
      local h = { old_start = 2, old_count = 2, new_start = 2, new_count = 1, old_lines = { "end", "end" }, new_lines = { "x" } }
      eq({ kind = "exact", range = { first = 2, last = 3 } }, mapping.map_hunk(h, drift.compute(base, base)))
    end,
  },
  {
    supported = false,
    input = "a drift whose new side is empty (a Neovim buffer always has a line)",
    check = function(mapping, drift)
      local h = { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "a" }, new_lines = { "b" } }
      eq({ kind = "exact", range = { first = 1, last = 1 } }, mapping.map_hunk(h, drift.identity(1)))
      raises("map_hunk", mapping.map_hunk, h, drift.compute({ "a" }, {}))
    end,
  },
  {
    supported = false,
    input = "a hunk whose old lines run past the drift's old side",
    check = function(mapping, drift)
      local h = { old_start = 2, old_count = 2, new_start = 2, new_count = 1, old_lines = { "b", "c" }, new_lines = { "x" } }
      eq({ kind = "exact", range = { first = 2, last = 3 } }, mapping.map_hunk(h, drift.identity(3)))
      raises("map_hunk", mapping.map_hunk, h, drift.identity(2))
    end,
  },
  {
    supported = false,
    input = "capturing an anchor outside its file's lines",
    check = function(_, _, placement)
      local lines = { "a", "b", "c" }
      eq({ range = { first = 2, last = 3 }, snapshot = { "b", "c" } }, placement.capture(lines, { first = 2, last = 3 }))
      raises("capture", placement.capture, lines, { first = 3, last = 4 })
      raises("capture", placement.capture, lines, { first = 0, last = 1 })
      raises("capture", placement.capture, lines, { first = 3, last = 2 })
    end,
  },
  {
    supported = false,
    input = "relocating an anchor through a drift whose old side ends before the anchor",
    check = function(_, drift, placement)
      local a = placement.capture({ "a", "b", "c", "d" }, { first = 3, last = 4 })
      eq({ kind = "anchored", range = { first = 3, last = 4 } }, placement.relocate(a, drift.identity(4)))
      raises("relocate", placement.relocate, a, drift.identity(3))
    end,
  },
  {
    supported = false,
    input = "composing drifts whose sides do not meet (a.new_len ~= b.old_len)",
    check = function(_, drift)
      local both = drift.compose(drift.identity(3), drift.identity(3))
      eq({ 3, 3 }, { both.old_len, both.new_len })
      eq({ kind = "same", range = { first = 1, last = 3 } }, drift.translate_range(both, { first = 1, last = 3 }))
      raises("compose needs a%.new_len == b%.old_len", drift.compose, drift.identity(3), drift.identity(4))
    end,
  },
}

describe("supported domain", function()
  for _, row in ipairs(DOMAIN) do
    local title = row.supported and "FR-002: supported: " or "FR-002: unsupported, raises: "
    it(title .. row.input, function()
      row.check(require("lookout.core.mapping"), require("lookout.core.drift"), require("lookout.core.placement"))
    end)
  end
end)
