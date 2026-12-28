-- core/inline: a head file drawn over itself (FR-033, AS-025). Pure: base and head lines in, an
-- InlineRender out: deleted base lines as virtual lines, added head lines, changed words, folds of
-- unchanged runs beyond 3 context lines, and the hunk starts ]c / [c visit; its hunks and folds in the base's lines.

local function R(first, last)
  return { first = first, last = last }
end

---`prefix .. i` for i in from..to.
local function numbered(prefix, from, to)
  local out = {}
  for i = from, to do
    out[#out + 1] = prefix .. i
  end
  return out
end

---The line lists joined in order.
local function cat(...)
  local out = {}
  for _, list in ipairs({ ... }) do
    vim.list_extend(out, list)
  end
  return out
end

local NOTHING = { virt_lines = {}, added = {}, words = {}, folds = {}, hunks = {} }

---Lines over a small alphabet, so duplicates are common and the diff has real choices to make.
local gen = require("support.gen")
local ASSIGNMENTS = gen.ALPHABETS.assignments

---A random edit of `old`: lines kept, replaced, deleted, inserted, and lines edited word by word.
local function edited(rand, old)
  local new = {}
  for _, line in ipairs(old) do
    local roll = rand(1, 10)
    if roll <= 6 then
      new[#new + 1] = line
    elseif roll == 7 then
      new[#new + 1] = line .. " -- edited"
    elseif roll == 8 then
      new[#new + 1] = "fresh " .. rand(1, 1000)
      new[#new + 1] = line
    end -- 9, 10: deleted
  end
  return new
end

local function random_case(rand)
  if rand(1, 2) == 1 then
    return {
      base = gen.random_lines(rand, { max = 30, alphabet = ASSIGNMENTS }),
      head = gen.random_lines(rand, { max = 30, alphabet = ASSIGNMENTS }),
    }
  end
  local base = gen.random_lines(rand, { max = 40, alphabet = ASSIGNMENTS })
  return { base = base, head = edited(rand, base) }
end

---The base rebuilt from the render alone: before head line i its virtual lines, then head line i
---unless it was added; the virtual lines after the last line close it.
local function rebuild_base(head, r)
  local virt_above = {}
  for _, v in ipairs(r.virt_lines) do
    virt_above[v.above] = v.lines
  end
  local added = {}
  for _, n in ipairs(r.added) do
    added[n] = true
  end
  local out = {}
  for i = 1, #head + 1 do
    vim.list_extend(out, virt_above[i] or {})
    if i <= #head and not added[i] then
      out[#out + 1] = head[i]
    end
  end
  return out
end

---The head lines within 3 lines of a change: an added line, or the boundary a deletion sits on.
local function near_change(head, r)
  local near = {}
  local function mark(first, last)
    for i = math.max(1, first), math.min(#head, last) do
      near[i] = true
    end
  end
  for _, n in ipairs(r.added) do
    mark(n - 3, n + 3)
  end
  for _, v in ipairs(r.virt_lines) do
    mark(v.above - 3, v.above + 2)
  end
  return near
end

local function ascending(list, key, what)
  for i = 2, #list do
    truthy(key(list[i - 1]) < key(list[i]), what .. " not strictly ascending at " .. i)
  end
end

local function id(x)
  return x
end

describe("inline.render", function()
  -- AS-025's file: head lines 1-2 added, 2 base lines replaced by head line 32 (one word changed),
  -- head line 47 added, 62 head lines in all.
  local BASE = cat(numbered("c", 1, 29), { "local secure = false", "local legacy = 1" }, numbered("c", 30, 58))
  local HEAD = cat(
    { "new 1", "new 2" },
    numbered("c", 1, 29),
    { "local secure = true" },
    numbered("c", 30, 43),
    { "added 47" },
    numbered("c", 44, 58)
  )

  it("AS-025: draws AS-025's file: virtual deletions, added lines, the changed word, folds and hunks", function()
    local inline = require("lookout.core.inline")
    eq(62, #HEAD)
    eq({
      virt_lines = { { above = 32, lines = { "local secure = false", "local legacy = 1" } } },
      added = { 1, 2, 32, 47 },
      words = { { line = 32, col = 15, end_col = 19 } },
      folds = { R(6, 28), R(36, 43), R(51, 62) },
      hunks = { 1, 32, 47 },
    }, inline.render(BASE, HEAD))
  end)

  it("AS-012: draws a file with every kind of change as its former hunk-rebuilding loop did: an edit, an insertion, a moved line, deletions inside and at the end", function()
    local inline = require("lookout.core.inline")
    local base = { "local x = 1", "keep 1", "keep 2", "gone", "keep 3", "p", "q", "keep 4", "tail" }
    local head = { "local x = 2", "keep 1", "inserted", "keep 2", "keep 3", "q", "p", "keep 4" }
    eq({
      virt_lines = {
        { above = 1, lines = { "local x = 1" } },
        { above = 5, lines = { "gone" } },
        { above = 6, lines = { "p" } },
        { above = 9, lines = { "tail" } },
      },
      added = { 1, 3, 7 },
      words = { { line = 1, col = 10, end_col = 11 } },
      folds = {},
      hunks = { 1, 3, 5, 6, 7, 8 },
    }, inline.render(base, head))
  end)

  it("puts a deletion's lines above the line that follows it and starts its hunk there", function()
    local inline = require("lookout.core.inline")
    eq({
      virt_lines = { { above = 3, lines = { "c", "d" } } },
      added = {},
      words = {},
      folds = {},
      hunks = { 3 },
    }, inline.render({ "a", "b", "c", "d", "e", "f" }, { "a", "b", "e", "f" }))
  end)

  it("puts a deletion at the end below the last line (above = line count + 1), its hunk on the last line", function()
    local inline = require("lookout.core.inline")
    eq({
      virt_lines = { { above = 3, lines = { "d" } } },
      added = {},
      words = {},
      folds = {},
      hunks = { 2 },
    }, inline.render({ "a", "b", "d" }, { "a", "b" }))
  end)

  it("draws a new file as all added and a deleted file as all virtual, one hunk at line 1", function()
    local inline = require("lookout.core.inline")
    eq({ virt_lines = {}, added = { 1, 2 }, words = {}, folds = {}, hunks = { 1 } }, inline.render({}, { "a", "b" }))
    eq(
      { virt_lines = { { above = 1, lines = { "a", "b" } } }, added = {}, words = {}, folds = {}, hunks = { 1 } },
      inline.render({ "a", "b" }, {})
    )
    eq(NOTHING, inline.render({}, {}))
  end)

  it("folds the whole of an unchanged file and has no hunk to visit", function()
    local inline = require("lookout.core.inline")
    eq({ virt_lines = {}, added = {}, words = {}, folds = { R(1, 3) }, hunks = {} }, inline.render({ "a", "b", "c" }, { "a", "b", "c" }))
  end)

  it("keeps 3 context lines on each side: 6 unchanged lines between two changes stay open, 7 fold their middle line", function()
    local inline = require("lookout.core.inline")
    local six = inline.render(cat({ "x" }, numbered("u", 1, 6), { "y" }), cat({ "X" }, numbered("u", 1, 6), { "Y" }))
    eq({}, six.folds)
    eq({ 1, 8 }, six.hunks)
    local seven = inline.render(cat({ "x" }, numbered("u", 1, 7), { "y" }), cat({ "X" }, numbered("u", 1, 7), { "Y" }))
    eq({ R(5, 5) }, seven.folds)
    eq({ 1, 9 }, seven.hunks)
  end)

  it("keeps 3 context lines on each side of a deletion", function()
    local inline = require("lookout.core.inline")
    local base = cat(numbered("u", 1, 10), { "gone" }, numbered("v", 1, 10))
    local r = inline.render(base, cat(numbered("u", 1, 10), numbered("v", 1, 10)))
    eq({ { above = 11, lines = { "gone" } } }, r.virt_lines)
    eq({ R(1, 7), R(14, 20) }, r.folds)
    eq({ 11 }, r.hunks)
  end)

  it("keeps the base lines the drift reports as moved: a swapped block draws as a deletion and an insertion", function()
    local inline = require("lookout.core.inline")
    local drift = require("lookout.core.drift")
    ---The base lines the drift reports moved, as base line -> head line.
    local function moved(base, head)
      local d, out = drift.compute(base, head), {}
      for n = 1, #base do
        local t = drift.translate_line(d, n)
        if t.kind == "moved" then
          out[n] = t.line
        end
      end
      return out
    end
    ---The laws every render keeps, checked on this example.
    local function lawful(base, head, r)
      ascending(r.hunks, id, "hunks")
      ascending(r.folds, function(f)
        return f.first
      end, "folds")
      for k, f in ipairs(r.folds) do
        truthy(f.first <= f.last, "empty fold " .. k)
        if k > 1 then
          truthy(r.folds[k - 1].last < f.first, "folds overlap at " .. k)
        end
      end
      eq(base, rebuild_base(head, r))
    end

    -- base {a,b,c,d} against head {c,d,a,b}: c and d move up two lines, a and b are deleted then added.
    local base, head = { "a", "b", "c", "d" }, { "c", "d", "a", "b" }
    eq({ [3] = 1, [4] = 2 }, moved(base, head))
    local r = inline.render(base, head)
    eq({
      virt_lines = { { above = 1, lines = { "a", "b" } } },
      added = { 3, 4 },
      words = {},
      folds = {},
      hunks = { 1, 3 },
    }, r)
    lawful(base, head, r)

    -- the same swap between unchanged runs: the moved lines stay open as context, the runs beyond fold
    local wide_base = cat(numbered("u", 1, 10), base, numbered("v", 1, 10))
    local wide_head = cat(numbered("u", 1, 10), head, numbered("v", 1, 10))
    eq({ [13] = 11, [14] = 12 }, moved(wide_base, wide_head))
    local wide = inline.render(wide_base, wide_head)
    eq({
      virt_lines = { { above = 11, lines = { "a", "b" } } },
      added = { 13, 14 },
      words = {},
      folds = { R(1, 7), R(18, 24) },
      hunks = { 11, 13 },
    }, wide)
    lawful(wide_base, wide_head, wide)
  end)

  it("pairs a change's lines in order: word spans on the paired head lines, the rest only added", function()
    local inline = require("lookout.core.inline")
    local r = inline.render(
      { "keep", "local a = 1", "return a", "keep" },
      { "keep", "local a = 2", "return a + b", "print(a)", "keep" }
    )
    eq({ { above = 2, lines = { "local a = 1", "return a" } } }, r.virt_lines)
    eq({ 2, 3, 4 }, r.added)
    eq({ { line = 2, col = 10, end_col = 11 }, { line = 3, col = 8, end_col = 12 } }, r.words)
    eq({ 2 }, r.hunks)
  end)

  it("gives a line several changed words in order, and none to a pure insertion", function()
    local inline = require("lookout.core.inline")
    local r = inline.render({ "foo(a, b)" }, { "bar(a, c)", "inserted" })
    eq({ { line = 1, col = 0, end_col = 3 }, { line = 1, col = 7, end_col = 8 } }, r.words)
    eq({ 1, 2 }, r.added)
    local inserted = inline.render({ "a", "b" }, { "a", "new", "b" })
    eq({}, inserted.words)
    eq({}, inserted.virt_lines)
    eq({ 2 }, inserted.added)
  end)

  it("keeps the head's line count: rebuilding the base from the head and the render gives it back", function()
    local inline = require("lookout.core.inline")
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      eq(case.base, rebuild_base(case.head, r))
      local deleted = 0
      for _, v in ipairs(r.virt_lines) do
        truthy(1 <= v.above and v.above <= #case.head + 1, "virtual lines outside the head: " .. v.above)
        truthy(#v.lines > 0, "empty virtual lines at " .. v.above)
        deleted = deleted + #v.lines
      end
      eq(#case.base - (#case.head - #r.added), deleted, "virtual lines are the deleted base lines")
      for _, n in ipairs(r.added) do
        truthy(1 <= n and n <= #case.head, "added line outside the head: " .. n)
      end
      ascending(r.virt_lines, function(v)
        return v.above
      end, "virtual lines")
      ascending(r.added, id, "added")
    end)
  end)

  it("gives a deletion above the last line and one ending the file the last line as one hunk", function()
    local inline = require("lookout.core.inline")
    eq({
      virt_lines = { { above = 2, lines = { "x" } }, { above = 3, lines = { "y" } } },
      added = {},
      words = {},
      folds = {},
      hunks = { 2 },
    }, inline.render({ "a", "x", "b", "y" }, { "a", "b" }))
  end)

  it("hunks ascend: the distinct lines changes start on, each its first added line or where its deletion shows", function()
    local inline = require("lookout.core.inline")
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      ascending(r.hunks, id, "hunks")
      local added, starts = {}, {}
      for _, n in ipairs(r.added) do
        added[n] = true
        if not added[n - 1] then
          starts[n] = true -- an added run begins a change
        end
      end
      for _, v in ipairs(r.virt_lines) do
        -- a deletion shows on the line after it, or on the last line when it ends the file
        starts[math.max(1, math.min(v.above, #case.head))] = true
      end
      local want = vim.tbl_keys(starts)
      table.sort(want)
      eq(want, r.hunks)
      for _, n in ipairs(r.hunks) do
        truthy(1 <= n and n <= math.max(1, #case.head), "hunk outside the buffer: " .. n)
      end
    end)
  end)

  it("folds exactly the head lines farther than 3 lines from every change, as maximal runs", function()
    local inline = require("lookout.core.inline")
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      local near = near_change(case.head, r)
      local folded = {}
      for k, f in ipairs(r.folds) do
        truthy(1 <= f.first and f.first <= f.last and f.last <= #case.head, "fold outside the head")
        if k > 1 then
          truthy(r.folds[k - 1].last + 1 < f.first, "folds overlap or touch")
        end
        for i = f.first, f.last do
          folded[i] = true
        end
      end
      for i = 1, #case.head do
        eq(not near[i], folded[i] == true, "line " .. i)
      end
    end)
  end)

  it("puts word spans on added lines only, inside the line, in order", function()
    local inline = require("lookout.core.inline")
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      local added = {}
      for _, n in ipairs(r.added) do
        added[n] = true
      end
      for k, w in ipairs(r.words) do
        truthy(added[w.line], "word span on an unchanged line " .. w.line)
        truthy(0 <= w.col and w.col < w.end_col and w.end_col <= #case.head[w.line], "span outside its line")
        local prev = r.words[k - 1]
        if prev then
          truthy(prev.line < w.line or (prev.line == w.line and prev.end_col < w.col), "spans out of order")
        end
      end
    end)
  end)

  it("draws nothing but folds for a file against itself", function()
    local inline = require("lookout.core.inline")
    property(function(rand)
      return gen.random_lines(rand, { max = 30, alphabet = ASSIGNMENTS })
    end, function(lines)
      local folds = #lines > 0 and { R(1, #lines) } or {}
      eq({ virt_lines = {}, added = {}, words = {}, folds = folds, hunks = {} }, inline.render(lines, lines))
    end)
  end)
end)

-- translate ----------------------------------------------------------------------------------------------

describe("inline.translate: a render drawn on the version of the file that is really there", function()
  local inline = require("lookout.core.inline")
  local BASE = cat({ "a1", "old", "a3", "gone", "a5" }, numbered("k", 1, 12), { "end", "tail" })
  local HEAD = cat({ "a1", "new 1", "new 2", "a3", "a5" }, numbered("k", 1, 12), { "end" })
  local RENDER = inline.render(BASE, HEAD)

  local function translate(to)
    return inline.translate(RENDER, HEAD, to)
  end

  it("the version itself draws the render as it is, each change starting on its own line", function()
    local r, stops = translate(vim.deepcopy(HEAD))
    eq(RENDER, r)
    eq({ 2, 5, 18 }, RENDER.hunks)
    eq({ { line = 2, version = 2 }, { line = 5, version = 5 }, { line = 18, version = 18 } }, stops)
  end)

  it("lines the real file inserted above move every mark down", function()
    local r, stops = translate(cat({ "mine", "mine too" }, HEAD))
    eq({ 4, 5 }, r.added)
    eq({ 4, 7, 21 }, vim.tbl_map(function(v)
      return v.above
    end, r.virt_lines), "the deletion ending the file stays below its last line")
    eq({ 4, 7, 20 }, r.hunks)
    eq({ { line = 4, version = 2 }, { line = 7, version = 5 }, { line = 20, version = 18 } }, stops)
    eq({ R(RENDER.folds[1].first + 2, RENDER.folds[1].last + 2) }, r.folds)
    for i, w in ipairs(r.words) do
      eq({ RENDER.words[i].line + 2, RENDER.words[i].col }, { w.line, w.col })
    end
  end)

  it("marks on a line the real file changed are dropped, and its change starts at the next added line left", function()
    local to = vim.deepcopy(HEAD)
    to[2] = "rewritten here"
    local r, stops = translate(to)
    eq({ 3 }, r.added)
    eq({}, vim.tbl_filter(function(w)
      return w.line == 2
    end, r.words))
    eq({ { line = 3, version = 3 }, { line = 5, version = 5 }, { line = 18, version = 18 } }, stops)
    eq({ 5, 19 }, vim.tbl_map(function(v)
      return v.above
    end, r.virt_lines), "the lines deleted above it go with it")
  end)

  it("a change none of whose lines is left, and a deletion whose line is gone, are no stop", function()
    local r, stops = translate(cat({ "a1", "x", "a3", "y" }, numbered("k", 1, 12), { "end" }))
    eq({}, r.added)
    eq({ 17 }, r.hunks)
    eq({ { line = 17, version = 18 } }, stops)
  end)

  it("a fold leaves what the real file changed or inserted in it open", function()
    local to = vim.deepcopy(HEAD)
    local f = RENDER.folds[1]
    to[f.first + 1] = "changed"
    table.insert(to, f.first + 4, "inserted")
    local r = translate(to)
    eq({ R(f.first, f.first), R(f.first + 2, f.first + 3), R(f.first + 5, f.last + 1) }, r.folds)
  end)

  it("a file whose version is empty shows its deletion at the top of whatever is there, and an emptied one nothing", function()
    local emptied = inline.render({ "one", "two" }, {})
    local r, stops = inline.translate(emptied, {}, { "mine" })
    eq({ { above = 1, lines = { "one", "two" } } }, r.virt_lines)
    eq({ { line = 1, version = 1 } }, stops)
    eq(NOTHING, (translate({})))
  end)

  it("property: every mark left is on a line the version and the real file share, in order and inside the file", function()
    property(function(rand)
      local case = random_case(rand)
      return { base = case.base, head = case.head, now = edited(rand, case.head) }
    end, function(c)
      local render = inline.render(c.base, c.head)
      local before = vim.deepcopy(render)
      local r, stops = inline.translate(render, c.head, c.now)
      eq(before, render, "the render is not changed")
      local texts = {}
      for _, n in ipairs(render.added) do
        texts[c.head[n]] = true
      end
      for k, n in ipairs(r.added) do
        truthy(texts[c.now[n]], "an added mark on a line the change did not add: " .. n)
        truthy(k == 1 or r.added[k - 1] < n, "added out of order")
      end
      for _, w in ipairs(r.words) do
        truthy(w.end_col <= #c.now[w.line], "a word span outside its line")
      end
      for _, v in ipairs(r.virt_lines) do
        truthy(1 <= v.above and v.above <= #c.now + 1, "deleted lines outside the file")
      end
      for k, f in ipairs(r.folds) do
        truthy(1 <= f.first and f.first <= f.last and f.last <= #c.now, "a fold outside the file")
        truthy(k == 1 or r.folds[k - 1].last < f.first, "folds overlap")
      end
      for k, s in ipairs(stops) do
        eq(r.hunks[k], s.line)
        truthy(k == 1 or stops[k - 1].line < s.line, "stops out of order")
        if #c.head > 0 then
          eq(c.head[s.version], c.now[s.line], "a stop is one line in both")
        end
      end
    end)
  end)
end)

describe("inline.line_in: where a line of one version is in another", function()
  it("goes with its text; one that is gone is where it was; one past the end is the last", function()
    local line_in = require("lookout.core.inline").line_in
    local from, to = { "a", "b", "c" }, { "new", "a", "c" }
    eq({ 2, 3, 3 }, { line_in(from, to, 1), line_in(from, to, 3), line_in(from, to, 99) })
    local gone = line_in(from, to, 2)
    truthy(2 <= gone and gone <= 3, "between its neighbours: " .. gone)
    eq({ 1, 1 }, { line_in({}, to, 7), line_in(from, {}, 2) })
  end)

  it("line_map answers each line as line_in does, inside the other version, never a later line earlier", function()
    local m = require("lookout.core.inline")
    property(function(rand)
      local from = gen.random_lines(rand, { max = 20, alphabet = ASSIGNMENTS })
      return { from = from, to = gen.random_edit(rand, from) }
    end, function(case)
      local at, last = m.line_map(case.from, case.to), 1
      for line = 1, #case.from + 1 do
        local now = at(line)
        eq(m.line_in(case.from, case.to, line), now)
        truthy(last <= now and now <= math.max(1, #case.to), ("line %d is at %d, after %d"):format(line, now, last))
        last = now
      end
    end)
  end)
end)

-- The base's side of a render ----------------------------------------------------------------------------------

local inline = require("lookout.core.inline")

---Each change's base side, found by walking head and base together through the render: a deletion's
---first deleted base line, an insertion's following base line (#base + 1 past the end).
---@param head string[]
---@param r lookout.InlineRender
---@return integer[] sides
---@return integer walked   the base lines the walk passed, #base when the render is whole
local function base_sides(head, r)
  local virt_above, added = {}, {}
  for _, v in ipairs(r.virt_lines) do
    virt_above[v.above] = v.lines
  end
  for _, n in ipairs(r.added) do
    added[n] = true
  end
  local sides, walked = {}, 0
  for i = 1, #head + 1 do
    local deleted = virt_above[i]
    if deleted then
      sides[#sides + 1] = walked + 1
      walked = walked + #deleted
    end
    if added[i] and not deleted and not added[i - 1] then
      sides[#sides + 1] = walked + 1
    elseif i <= #head and not added[i] then
      walked = walked + 1
    end
  end
  return sides, walked
end

describe("inline.base_hunks", function()
  it("clamps an insertion ending the file to the base's last line", function()
    local base, head = { "a", "b", "c" }, { "a", "b", "c", "d" }
    eq({ 3 }, inline.base_hunks(inline.render(base, head), #base))
  end)

  it("gives two hunks with one base side a single stop", function()
    -- X goes in above c (base side: c, line 3); Y ends the file (base side past the end, clamped to 3)
    local base, head = { "a", "b", "c" }, { "a", "b", "X", "c", "Y" }
    local r = inline.render(base, head)
    eq({ 3, 5 }, r.hunks, "two hunks in the head")
    eq({ 3 }, inline.base_hunks(r, #base))
  end)

  it("stops on line 1 of an empty base", function()
    eq({ 1 }, inline.base_hunks(inline.render({}, { "x", "y" }), 0))
  end)

  it("answers no stop for an unchanged file", function()
    eq({}, inline.base_hunks(inline.render({ "a", "b" }, { "a", "b" }), 2))
  end)

  it("stops once on each change's base side, strictly ascending, never past the base", function()
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      local sides, walked = base_sides(case.head, r)
      eq(#case.base, walked, "the walk passed every base line")
      local last = math.max(1, #case.base)
      local stops = inline.base_hunks(r, #case.base)
      local want = {}
      for _, side in ipairs(sides) do
        want[math.min(side, last)] = true
      end
      local got = {}
      for i, line in ipairs(stops) do
        truthy(1 <= line and line <= last, ("stop %d outside the base's 1..%d"):format(line, last))
        truthy(i == 1 or stops[i - 1] < line, "stops not strictly ascending: " .. vim.inspect(stops))
        got[line] = true
      end
      eq(want, got, "one stop per base side")
    end)
  end)
end)

describe("inline.base_folds", function()
  it("property: each fold holds the same code in the base as in the head, in order", function()
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      local folds = inline.base_folds(r)
      eq(#r.folds, #folds)
      for i, f in ipairs(r.folds) do
        eq(vim.list_slice(case.head, f.first, f.last), vim.list_slice(case.base, folds[i].first, folds[i].last), "fold " .. i)
      end
    end)
  end)
end)
