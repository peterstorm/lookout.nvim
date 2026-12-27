-- core/drift: the single line-translation primitive (AD-6, FR-053, SC-001). Pure: a line-index diff of
-- two line lists, and translations of old lines and ranges through it.

---@param first integer
---@param last integer
local function R(first, last)
  return { first = first, last = last }
end

---Every range inside 1..n.
---@param n integer
---@return { first: integer, last: integer }[]
local function all_ranges(n)
  local out = {}
  for first = 1, n do
    for last = first, n do
      out[#out + 1] = R(first, last)
    end
  end
  return out
end

local function preserved(t)
  return t.kind == "same" or t.kind == "moved"
end

---Lines over a small alphabet, so duplicates are common and the diff has real choices to make.
local gen = require("support.gen")
local LETTERS = gen.ALPHABETS.letters

---Distinct lines, so every kept line is the only match for itself and an edit script is the one
---correct diff.
local function unique_lines(rand, max_len)
  local lines = {}
  for i = 1, rand(0, max_len) do
    lines[i] = "x" .. i
  end
  return lines
end

---Applies a random edit script to `old` and records, independently of any diff, where each old line
---lands. Fresh lines are `prefix .. k`, distinct from every input line.
---@return string[] new
---@return table<integer, integer> fate  old line -> new line; absent when the edit removed it
local function edit(rand, old, prefix)
  local new, fate, fresh = {}, {}, 0
  local function add_fresh(count)
    for _ = 1, count do
      fresh = fresh + 1
      new[#new + 1] = prefix .. fresh
    end
  end
  for i, line in ipairs(old) do
    local roll = rand(1, 10)
    if roll <= 7 then
      new[#new + 1] = line
      fate[i] = #new
    elseif roll == 9 then
      add_fresh(rand(1, 3)) -- replaced
    elseif roll == 10 then
      add_fresh(rand(1, 3)) -- inserted above
      new[#new + 1] = line
      fate[i] = #new
    end -- 8: deleted
  end
  if rand(1, 5) == 1 then
    add_fresh(rand(1, 3)) -- appended
  end
  return new, fate
end

---Where the edit script says a range lands: its lines all kept and still adjacent, or nil.
local function expected_range(fate, r)
  for i = r.first, r.last do
    if not fate[i] or (i > r.first and fate[i] ~= fate[i - 1] + 1) then
      return nil
    end
  end
  return R(fate[r.first], fate[r.last])
end

---Every old line's translation, read through translate_line since a Drift is opaque.
local function each_line(drift, d)
  local out = {}
  for n = 1, d.old_len do
    out[n] = drift.translate_line(d, n)
  end
  return out
end

local function same(line)
  return { kind = "same", line = line }
end

describe("drift.compute", function()
  it("keeps every line of equal line lists in place", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute({ "a", "b", "c" }, { "a", "b", "c" })
    eq({ 3, 3 }, { d.old_len, d.new_len })
    eq({ same(1), same(2), same(3) }, each_line(drift, d))
  end)

  it("tells an edited line, an insertion and a deletion apart", function()
    local drift = require("lookout.core.drift")
    local edited = drift.compute({ "a", "b", "c" }, { "a", "B", "c" })
    eq({ same(1), { kind = "changed", line = 2 }, same(3) }, each_line(drift, edited))
    local inserted = drift.compute({ "a", "b", "c" }, { "a", "x", "b", "c" })
    eq({ 3, 4 }, { inserted.old_len, inserted.new_len })
    eq({ same(1), { kind = "moved", line = 3 }, { kind = "moved", line = 4 } }, each_line(drift, inserted))
    local deleted = drift.compute({ "a", "b", "c" }, { "a", "c" })
    eq({ same(1), { kind = "gone", line = 1 }, { kind = "moved", line = 2 } }, each_line(drift, deleted))
  end)

  it("handles empty line lists on either side", function()
    local drift = require("lookout.core.drift")
    local empty = drift.compute({}, {})
    eq({ 0, 0 }, { empty.old_len, empty.new_len })
    local grown = drift.compute({}, { "a", "b" })
    eq({ 0, 2 }, { grown.old_len, grown.new_len })
    local emptied = drift.compute({ "a" }, {})
    eq({ 1, 0 }, { emptied.old_len, emptied.new_len })
    eq({ { kind = "gone", line = 0 } }, each_line(drift, emptied))
  end)

  it("keeps a line holding a NUL (a newline in buffer lines) as one line", function()
    local drift = require("lookout.core.drift")
    local kept = drift.compute({ "a\nb", "c" }, { "a\nb", "c" })
    eq({ 2, 2 }, { kept.old_len, kept.new_len })
    eq({ same(1), same(2) }, each_line(drift, kept))
    eq({ { kind = "changed", line = 1 }, same(2) }, each_line(drift, drift.compute({ "a\nb", "c" }, { "a\nB", "c" })))
  end)

  it("falls back to vim.diff where vim.text.diff is missing (Neovim 0.10)", function()
    local drift = require("lookout.core.drift")
    local old, new = { "a", "b", "c" }, { "a", "B", "c" }
    local want = drift.compute(old, new)
    local had_text = vim.text ~= nil
    local text = vim.text or {}
    local real_text_diff, real_diff = text.diff, vim.diff
    -- vim.diff is the C function; vim.text.diff (0.11+) is a Lua wrapper calling vim.diff, so the spy
    -- below must not call it back
    local engine = assert(real_diff or real_text_diff, "this Neovim has no diff function")
    local calls = 0
    vim.text = text
    text.diff = nil
    vim.diff = function(...)
      calls = calls + 1
      return engine(...)
    end
    local ok, got = pcall(drift.compute, old, new)
    text.diff, vim.diff = real_text_diff, real_diff
    if not had_text then
      vim.text = nil
    end
    assert(ok, got)
    eq(1, calls)
    eq(want, got)
  end)
end)

describe("drift.identity", function()
  it("translates every range of n lines to itself", function()
    local drift = require("lookout.core.drift")
    local d = drift.identity(4)
    eq({ 4, 4 }, { d.old_len, d.new_len })
    for _, r in ipairs(all_ranges(4)) do
      eq({ kind = "same", range = r }, drift.translate_range(d, r))
    end
  end)

  it("equals the drift between a line list and itself", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      return gen.random_lines(rand, { max = 20, alphabet = LETTERS })
    end, function(lines)
      eq(drift.identity(#lines), drift.compute(lines, lines))
    end)
  end)
end)

describe("drift.translate_range", function()
  local old = { "a", "b", "c", "d", "e" }

  it("keeps an untouched range in place: same", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute(old, { "a", "b", "c", "d", "E" })
    eq({ kind = "same", range = R(1, 4) }, drift.translate_range(d, R(1, 4)))
  end)

  it("follows an untouched range that lines above shifted: moved", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute(old, { "x", "y", "a", "b", "c", "d", "e" })
    eq({ kind = "moved", range = R(4, 6) }, drift.translate_range(d, R(2, 4)))
    eq({ kind = "moved", range = R(3, 3) }, drift.translate_range(d, R(1, 1)))
  end)

  it("calls a range with an edited line changed, over the region that replaced it", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute(old, { "a", "B", "B2", "c", "d", "e" })
    eq({ kind = "changed", range = R(1, 4) }, drift.translate_range(d, R(1, 3)))
    eq({ kind = "changed", range = R(2, 3) }, drift.translate_range(d, R(2, 2)))
    eq({ kind = "moved", range = R(4, 6) }, drift.translate_range(d, R(3, 5)))
  end)

  it("calls a range with a line inserted inside it changed, but not one inserted at its edges", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute(old, { "a", "b", "x", "c", "d", "e" })
    eq({ kind = "changed", range = R(1, 4) }, drift.translate_range(d, R(1, 3)))
    eq({ kind = "same", range = R(1, 2) }, drift.translate_range(d, R(1, 2)))
    eq({ kind = "moved", range = R(4, 5) }, drift.translate_range(d, R(3, 4)))
  end)

  it("calls a partly deleted range changed and a wholly deleted one gone, near the line before it", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute(old, { "a", "d", "e" })
    eq({ kind = "changed", range = R(1, 1) }, drift.translate_range(d, R(1, 2)))
    eq({ kind = "gone", near = 1 }, drift.translate_range(d, R(2, 3)))
    eq({ kind = "moved", range = R(2, 3) }, drift.translate_range(d, R(4, 5)))
  end)

  it("puts a range deleted at the top of the file near line 0, above the first line", function()
    local drift = require("lookout.core.drift")
    eq({ kind = "gone", near = 0 }, drift.translate_range(drift.compute(old, { "c", "d", "e" }), R(1, 2)))
    eq({ kind = "gone", near = 0 }, drift.translate_range(drift.compute(old, {}), R(1, 5)))
  end)

  it("refuses a range that is not inside the drift's old lines", function()
    local drift = require("lookout.core.drift")
    local d = drift.identity(3)
    for _, r in ipairs({ R(0, 1), R(3, 4), R(2, 1) }) do
      truthy(not pcall(drift.translate_range, d, r), "accepted " .. vim.inspect(r))
    end
  end)

  it("SC-001: lands every range where the edit script put it, or reports it touched", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      local lines = unique_lines(rand, 15)
      local new, fate = edit(rand, lines, "y")
      return { old = lines, new = new, fate = fate }
    end, function(case)
      local d = drift.compute(case.old, case.new)
      for _, r in ipairs(all_ranges(#case.old)) do
        local want = expected_range(case.fate, r)
        local got = drift.translate_range(d, r)
        if want then
          eq({ kind = want.first == r.first and "same" or "moved", range = want }, got, vim.inspect(r))
        else
          truthy(not preserved(got), "touched range " .. vim.inspect(r) .. " came back " .. got.kind)
        end
      end
    end)
  end)

  it("SC-001: preserved ranges hold the same lines, every answer stays inside the new lines, and order holds", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      return {
        old = gen.random_lines(rand, { max = 12, alphabet = LETTERS }),
        new = gen.random_lines(rand, { max = 12, alphabet = LETTERS }),
      }
    end, function(case)
      local d = drift.compute(case.old, case.new)
      local answers = {}
      for _, r in ipairs(all_ranges(#case.old)) do
        local t = drift.translate_range(d, r)
        answers[#answers + 1] = { r = r, t = t }
        if t.kind == "gone" then
          truthy(t.near >= 0 and t.near <= #case.new, "near out of bounds: " .. t.near)
        else
          truthy(t.range.first >= 1 and t.range.first <= t.range.last and t.range.last <= #case.new, "out of bounds")
        end
        if preserved(t) then
          eq(vim.list_slice(case.old, r.first, r.last), vim.list_slice(case.new, t.range.first, t.range.last))
          eq(t.range.first == r.first, t.kind == "same")
        end
      end
      for _, x in ipairs(answers) do
        for _, y in ipairs(answers) do
          if x.r.last < y.r.first and preserved(x.t) and preserved(y.t) then
            truthy(x.t.range.last < y.t.range.first, "preserved ranges crossed")
          end
        end
      end
    end)
  end)
end)

describe("drift.translate_line", function()
  it("answers same, moved, changed (the first line of what replaced it) and gone (the line it followed)", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute({ "a", "b", "c", "d", "e", "f" }, { "x", "a", "B", "C", "f" })
    eq({ kind = "moved", line = 2 }, drift.translate_line(d, 1))
    eq({ kind = "changed", line = 3 }, drift.translate_line(d, 2))
    eq({ kind = "changed", line = 3 }, drift.translate_line(d, 5))
    eq({ kind = "moved", line = 5 }, drift.translate_line(d, 6))
    local deleted = drift.compute({ "a", "b", "c" }, { "a", "c" })
    eq({ kind = "same", line = 1 }, drift.translate_line(deleted, 1))
    eq({ kind = "gone", line = 1 }, drift.translate_line(deleted, 2))
    eq({ kind = "gone", line = 0 }, drift.translate_line(drift.compute({ "a", "b" }, { "b" }), 1))
  end)

  it("refuses a line outside the drift's old lines", function()
    local drift = require("lookout.core.drift")
    truthy(not pcall(drift.translate_line, drift.identity(2), 0))
    truthy(not pcall(drift.translate_line, drift.identity(2), 3))
  end)

  it("SC-001: agrees with the edit script, with the one-line range, and never runs backwards", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      local lines = unique_lines(rand, 20)
      local new, fate = edit(rand, lines, "y")
      return { old = lines, new = new, fate = fate }
    end, function(case)
      local d = drift.compute(case.old, case.new)
      local last_line = 0
      for n = 1, #case.old do
        local t = drift.translate_line(d, n)
        local as_range = drift.translate_range(d, R(n, n))
        eq({ kind = as_range.kind, line = as_range.near or as_range.range.first }, t, "line " .. n)
        if case.fate[n] then
          eq({ kind = case.fate[n] == n and "same" or "moved", line = case.fate[n] }, t)
        end
        truthy(t.line >= last_line, "line " .. n .. " ran backwards")
        truthy(t.line >= (t.kind == "gone" and 0 or 1) and t.line <= #case.new, "line " .. n .. " out of bounds")
        last_line = t.line
      end
    end)
  end)
end)

describe("drift.compose", function()
  ---Translates a range through `a` then, if it survived, through `b`.
  local function sequential(drift, a, b, r)
    local t1 = drift.translate_range(a, r)
    if not preserved(t1) then
      return t1
    end
    return drift.translate_range(b, t1.range)
  end

  it("keeps a region an edit touched and a later edit restored touched", function()
    local drift = require("lookout.core.drift")
    local a = drift.compute({ "a", "b", "c" }, { "a", "x", "b", "c" })
    local b = drift.compute({ "a", "x", "b", "c" }, { "a", "b", "c" })
    local ab = drift.compose(a, b)
    eq("changed", drift.translate_range(ab, R(1, 2)).kind)
    eq({ kind = "same", range = R(2, 3) }, drift.translate_range(ab, R(2, 3)))
  end)

  it("refuses drifts whose middle line lists differ in length", function()
    local drift = require("lookout.core.drift")
    truthy(not pcall(drift.compose, drift.identity(2), drift.identity(3)))
  end)

  it("SC-001: relocating through A then B equals relocating through compose(A, B)", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      return {
        x = gen.random_lines(rand, { max = 10, alphabet = LETTERS }),
        y = gen.random_lines(rand, { max = 10, alphabet = LETTERS }),
        z = gen.random_lines(rand, { max = 10, alphabet = LETTERS }),
      }
    end, function(case)
      local a, b = drift.compute(case.x, case.y), drift.compute(case.y, case.z)
      local ab = drift.compose(a, b)
      eq(#case.x, ab.old_len)
      eq(#case.z, ab.new_len)
      for _, r in ipairs(all_ranges(#case.x)) do
        local seq, got = sequential(drift, a, b, r), drift.translate_range(ab, r)
        eq(preserved(seq), preserved(got), vim.inspect(r))
        if preserved(seq) then
          eq({ kind = seq.range.first == r.first and "same" or "moved", range = seq.range }, got, vim.inspect(r))
        end
      end
    end)
  end)

  it("SC-001: follows every line kept by both edit scripts to where the second put it", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      local x = unique_lines(rand, 15)
      local y, fate_a = edit(rand, x, "y")
      local z, fate_b = edit(rand, y, "z")
      return { x = x, y = y, z = z, fate_a = fate_a, fate_b = fate_b }
    end, function(case)
      local ab = drift.compose(drift.compute(case.x, case.y), drift.compute(case.y, case.z))
      for n = 1, #case.x do
        local mid = case.fate_a[n]
        local final = mid and case.fate_b[mid]
        local t = drift.translate_line(ab, n)
        if final then
          eq({ kind = final == n and "same" or "moved", line = final }, t, "line " .. n)
        else
          truthy(not preserved(t), "line " .. n .. " was removed but came back " .. t.kind)
        end
      end
    end)
  end)

  it("has identity on either side and is associative", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      return {
        w = gen.random_lines(rand, { max = 8, alphabet = LETTERS }),
        x = gen.random_lines(rand, { max = 8, alphabet = LETTERS }),
        y = gen.random_lines(rand, { max = 8, alphabet = LETTERS }),
        z = gen.random_lines(rand, { max = 8, alphabet = LETTERS }),
      }
    end, function(case)
      local a, b, c = drift.compute(case.w, case.x), drift.compute(case.x, case.y), drift.compute(case.y, case.z)
      local left, right = drift.compose(drift.compose(a, b), c), drift.compose(a, drift.compose(b, c))
      local id_left, id_right = drift.compose(drift.identity(#case.w), a), drift.compose(a, drift.identity(#case.x))
      for _, r in ipairs(all_ranges(#case.w)) do
        eq(drift.translate_range(left, r), drift.translate_range(right, r), "associativity at " .. vim.inspect(r))
        eq(drift.translate_range(a, r), drift.translate_range(id_left, r), "left identity at " .. vim.inspect(r))
        eq(drift.translate_range(a, r), drift.translate_range(id_right, r), "right identity at " .. vim.inspect(r))
      end
    end)
  end)
end)

describe("drift.changes", function()
  ---A change: old lines old_before+1 .. old_before+old_count became new lines new_before+1 .. +new_count.
  local function C(old_before, old_count, new_before, new_count)
    return { old_before = old_before, old_count = old_count, new_before = new_before, new_count = new_count }
  end

  it("answers no change for equal lines, and one per edited, inserted or deleted stretch, in order", function()
    local drift = require("lookout.core.drift")
    eq({}, drift.changes(drift.compute({}, {})))
    eq({}, drift.changes(drift.compute({ "a", "b" }, { "a", "b" })))
    eq({}, drift.changes(drift.identity(3)))
    eq({ C(1, 1, 1, 1), C(3, 0, 3, 1) }, drift.changes(drift.compute({ "a", "b", "c" }, { "a", "B", "c", "d" })))
    eq({ C(0, 1, 0, 0), C(3, 0, 2, 2) }, drift.changes(drift.compute({ "a", "b", "c" }, { "b", "c", "x", "y" })))
  end)

  it("answers edge pairs: all added, all deleted, a trailing deletion", function()
    local drift = require("lookout.core.drift")
    eq({ C(0, 0, 0, 2) }, drift.changes(drift.compute({}, { "a", "b" })))
    eq({ C(0, 2, 0, 0) }, drift.changes(drift.compute({ "a", "b" }, {})))
    eq({ C(2, 1, 2, 0) }, drift.changes(drift.compute({ "a", "b", "c" }, { "a", "b" })))
  end)

  it("leaves out a scar: lines one drift inserted and the next removed again are no change", function()
    local drift = require("lookout.core.drift")
    local a = drift.compute({ "a", "b", "c" }, { "a", "x", "b", "c" })
    local b = drift.compute({ "a", "x", "b", "c" }, { "a", "b", "c" })
    eq({}, drift.changes(drift.compose(a, b)))
    local edited = drift.compute({ "a", "b", "c" }, { "a", "b", "C" })
    eq({ C(2, 1, 2, 1) }, drift.changes(drift.compose(drift.compose(a, b), edited)))
  end)

  it("answers fresh tables: changing them changes nothing of the drift", function()
    local drift = require("lookout.core.drift")
    local d = drift.compute({ "a", "b" }, { "a", "B" })
    drift.changes(d)[1].old_count = 0
    eq({ C(1, 1, 1, 1) }, drift.changes(d))
    eq({ kind = "changed", line = 2 }, drift.translate_line(d, 2))
  end)

  it("AS-011: an unchanged line translates to where the changes put it, a changed one does not, and changes are ordered and apart", function()
    local drift = require("lookout.core.drift")
    property(function(rand)
      local case = {
        x = gen.random_lines(rand, { max = 12, alphabet = LETTERS }),
        y = gen.random_lines(rand, { max = 12, alphabet = LETTERS }),
      }
      if rand(1, 2) == 1 then -- composed drifts carry scars
        case.z = gen.random_lines(rand, { max = 12, alphabet = LETTERS })
      end
      return case
    end, function(case)
      local d = drift.compute(case.x, case.y)
      if case.z then
        d = drift.compose(d, drift.compute(case.y, case.z))
      end
      local changes = drift.changes(d)
      local inside, dropped, brought = {}, 0, 0
      for k, c in ipairs(changes) do
        truthy(c.old_count > 0 or c.new_count > 0, "a scar at " .. k)
        truthy(c.old_before >= 0 and c.old_before + c.old_count <= d.old_len, "old side out of bounds at " .. k)
        truthy(c.new_before >= 0 and c.new_before + c.new_count <= d.new_len, "new side out of bounds at " .. k)
        local prev = changes[k - 1]
        if prev then
          truthy(c.old_before > prev.old_before + prev.old_count, "no kept old line before change " .. k)
          truthy(c.new_before > prev.new_before + prev.new_count, "no kept new line before change " .. k)
          eq(c.old_before - prev.old_before - prev.old_count, c.new_before - prev.new_before - prev.new_count, "kept lines pair up before " .. k)
        end
        for n = c.old_before + 1, c.old_before + c.old_count do
          inside[n] = true
        end
        dropped, brought = dropped + c.old_count, brought + c.new_count
      end
      eq(d.old_len - dropped, d.new_len - brought, "every kept old line has one kept new line")
      for n = 1, d.old_len do
        local t = drift.translate_line(d, n)
        if inside[n] then
          truthy(not preserved(t), "line " .. n .. " inside a change came back " .. t.kind)
        else
          local shift = 0
          for _, c in ipairs(changes) do
            if c.old_before < n then
              shift = shift + c.new_count - c.old_count
            end
          end
          eq({ kind = shift == 0 and "same" or "moved", line = n + shift }, t, "line " .. n)
        end
      end
    end)
  end)
end)

describe("drift.word_spans", function()
  it("finds nothing in equal lines", function()
    local drift = require("lookout.core.drift")
    eq({ old = {}, new = {} }, drift.word_spans("local x = 1", "local x = 1"))
  end)

  it("marks the changed word on each side as 0-based, end-exclusive byte columns", function()
    local drift = require("lookout.core.drift")
    eq(
      { old = { { col = 6, end_col = 7 } }, new = { { col = 6, end_col = 9 } } },
      drift.word_spans("local x = 1", "local foo = 1")
    )
  end)

  it("merges neighbouring changed words and leaves an added word only on the new side", function()
    local drift = require("lookout.core.drift")
    eq({ old = { { col = 4, end_col = 7 } }, new = { { col = 4, end_col = 7 } } }, drift.word_spans("let a.b = c", "let x:y = c"))
    eq({ old = {}, new = { { col = 3, end_col = 6 } } }, drift.word_spans("f(a)", "f(a, b)"))
  end)

  it("never splits a multibyte character", function()
    local drift = require("lookout.core.drift")
    eq({ old = { { col = 0, end_col = 5 } }, new = { { col = 0, end_col = 5 } } }, drift.word_spans("café x", "cafè x"))
  end)

  it("removing the spans leaves the same text on both sides, and spans are ordered and in bounds", function()
    local drift = require("lookout.core.drift")
    local pieces = { "foo", "bar", " ", "  ", ".", "(", ")", "é", "1", "_x", "\t" }
    local function line(rand)
      local parts = {}
      for i = 1, rand(0, 8) do
        parts[i] = pieces[rand(1, #pieces)]
      end
      return table.concat(parts)
    end
    local function without(s, spans)
      local out, at = {}, 0
      for i, span in ipairs(spans) do
        truthy(span.col >= at and span.col < span.end_col and span.end_col <= #s, "bad span " .. i)
        out[#out + 1] = s:sub(at + 1, span.col)
        at = span.end_col
      end
      out[#out + 1] = s:sub(at + 1)
      return table.concat(out)
    end
    property(function(rand)
      return { old = line(rand), new = line(rand) }
    end, function(case)
      local spans = drift.word_spans(case.old, case.new)
      eq(without(case.old, spans.old), without(case.new, spans.new))
      if case.old == case.new then
        eq({ old = {}, new = {} }, spans)
      end
    end)
  end)
end)
