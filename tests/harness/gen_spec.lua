-- tests/support/gen.lua: random lines and random edits for property specs. Each mapping in the module's
-- header is pinned here against the copy it replaces (verbatim below): the same seed, the same case.
local gen = require("support.gen")
local raises_precondition = require("core.support.contract").raises_precondition

---An independent deterministic rand(m, n) (an LCG), so two generators can be fed the same draws.
local function lcg(seed)
  local s = seed
  return function(m, n)
    s = (s * 1103515245 + 12345) % 2147483648
    return m + math.floor(s / 65536) % (n - m + 1)
  end
end

-- The copies, verbatim (names prefixed by their spec) ------------------------------------------------

local old = {}

function old.placement_lines(rand, max_len) -- placement_spec
  local lines = {}
  for i = 1, rand(1, max_len) do
    lines[i] = ({ "a", "b", "end", "", "}" })[rand(1, 5)]
  end
  return lines
end

function old.inline_lines(rand, max_len) -- inline_spec, file_pane_spec
  local lines = {}
  for i = 1, rand(0, max_len) do
    lines[i] = ({ "a", "b", "local x = 1", "local x = 2", "end", "" })[rand(1, 6)]
  end
  return lines
end

function old.mapping_lines(rand, min_len, max_len) -- mapping_spec
  local lines = {}
  for i = 1, rand(min_len, max_len) do
    lines[i] = ({ "a", "b", "end", "", "}" })[rand(1, 5)]
  end
  return lines
end

local WORDS = { "a", "b", "end", "", "}", "local x = 1", "`tick`", "  indented" }
function old.drafts_lines(rand, min, max) -- drafts_spec
  local lines = {}
  for i = 1, rand(min, max) do
    lines[i] = WORDS[rand(1, #WORDS)]
  end
  return lines
end

function old.drift_lines(rand, max_len) -- drift_spec
  local lines = {}
  for i = 1, rand(0, max_len) do
    lines[i] = ({ "a", "b", "c", "end", "" })[rand(1, 5)]
  end
  return lines
end

function old.branch_lines(rand, max_len) -- branch_review_spec
  local lines = {}
  for i = 1, rand(1, max_len) do
    lines[i] = ({ "a", "b", "end", "", "}", "x = 1" })[rand(1, 6)]
  end
  return lines
end

function old.placement_edit(rand, lines) -- placement_spec
  local out = {}
  for _, line in ipairs(lines) do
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
  return out
end

function old.mapping_edit(rand, base) -- mapping_spec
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

function old.drafts_edit(rand, lines) -- drafts_spec
  local out = {}
  for _, line in ipairs(lines) do
    local roll = rand(1, 10)
    if roll <= 6 then
      out[#out + 1] = line
    elseif roll <= 8 then
      out[#out + 1] = "rewritten " .. rand(1, 3)
    end
    if rand(1, 6) == 1 then
      out[#out + 1] = "inserted"
    end
  end
  return out
end

function old.branch_edit(rand, lines) -- branch_review_spec
  local out = {}
  for _, line in ipairs(lines) do
    local roll = rand(1, 10)
    if roll <= 6 then
      out[#out + 1] = line
    elseif roll <= 8 then
      out[#out + 1] = "local " .. rand(1, 3)
    end
    if rand(1, 6) == 1 then
      out[#out + 1] = "inserted " .. rand(1, 2)
    end
  end
  return #out > 0 and out or { "" }
end

-- Each copy and its replacement call ------------------------------------------------------------------

local A = gen.ALPHABETS
local LINES = {
  { "placement", old.placement_lines,function(rand, n)
    return gen.random_lines(rand, { min = 1, max = n })
  end },
  { "inline/file_pane", old.inline_lines, function(rand, n)
    return gen.random_lines(rand, { max = n, alphabet = A.assignments })
  end },
  { "drift", old.drift_lines, function(rand, n)
    return gen.random_lines(rand, { max = n, alphabet = A.letters })
  end },
  { "branch_review", old.branch_lines, function(rand, n)
    return gen.random_lines(rand, { min = 1, max = n, alphabet = A.branch })
  end },
}
local RANGED = {
  { "mapping", old.mapping_lines, function(rand, lo, hi)
    return gen.random_lines(rand, { min = lo, max = hi })
  end },
  { "drafts", old.drafts_lines, function(rand, lo, hi)
    return gen.random_lines(rand, { min = lo, max = hi, alphabet = A.words })
  end },
}
local EDITS = {
  { "placement", old.placement_edit,function(rand, lines)
    return gen.random_edit(rand, lines)
  end },
  { "mapping", old.mapping_edit, function(rand, lines)
    return gen.random_edit(rand, lines, { non_empty = true })
  end },
  { "drafts", old.drafts_edit, function(rand, lines)
    return gen.random_edit(rand, lines, { rewrite = "rewritten " })
  end },
  { "branch_review", old.branch_edit, function(rand, lines)
    return gen.random_edit(rand, lines, { numbered_inserts = true, non_empty = true })
  end },
}

describe("support.gen replaces the spec copies draw for draw", function()
  it("property: random_lines(rand, opts) is each random_lines copy on the same draws", function()
    property(function(rand)
      return { seed = rand(1, 2 ^ 30), n = rand(1, 20), lo = rand(0, 3) }
    end, function(c)
      for _, v in ipairs(LINES) do
        local a, b = lcg(c.seed), lcg(c.seed)
        eq(v[2](a, c.n), v[3](b, c.n), v[1])
        eq(a(1, 1e9), b(1, 1e9), v[1] .. ": the same number of draws")
      end
      for _, v in ipairs(RANGED) do
        local a, b = lcg(c.seed), lcg(c.seed)
        eq(v[2](a, c.lo, c.lo + c.n), v[3](b, c.lo, c.lo + c.n), v[1])
        eq(a(1, 1e9), b(1, 1e9), v[1] .. ": the same number of draws")
      end
    end)
  end)

  it("property: random_edit(rand, lines, opts) is each random_edit copy on the same draws", function()
    property(function(rand)
      local lines = {}
      for i = 1, rand(0, 12) do
        lines[i] = ({ "a", "b", "" })[rand(1, 3)]
      end
      return { seed = rand(1, 2 ^ 30), lines = lines }
    end, function(c)
      for _, v in ipairs(EDITS) do
        local a, b = lcg(c.seed), lcg(c.seed)
        eq(v[2](a, c.lines), v[3](b, c.lines), v[1])
        eq(a(1, 1e9), b(1, 1e9), v[1] .. ": the same number of draws")
      end
    end)
  end)
end)

describe("support.gen contract", function()
  it("random_lines draws between min (default 0) and max lines from the alphabet", function()
    property(function(rand)
      return { seed = rand(1, 2 ^ 30), min = rand(0, 3), extra = rand(0, 5) }
    end, function(c)
      local lines = gen.random_lines(lcg(c.seed), { min = c.min, max = c.min + c.extra })
      truthy(#lines >= c.min and #lines <= c.min + c.extra, #lines)
      for _, l in ipairs(lines) do
        truthy(vim.tbl_contains(A.default, l), l)
      end
    end)
    local n = gen.random_lines(lcg(1), { max = 0 })
    eq({}, n)
  end)

  it("random_lines refuses a call without opts.max (the old positional forms)", function()
    raises_precondition("random_lines", gen.random_lines, lcg(1), 5)
    raises_precondition("random_lines", gen.random_lines, lcg(1), { min = 1 })
  end)

  it("random_edit never answers an empty file with non_empty, and keeps lines in order", function()
    eq({ "" }, gen.random_edit(function(m, n)
      return n == 10 and 10 or 2 -- every line deleted, nothing inserted
    end, { "a", "b" }, { non_empty = true }))
    eq({}, gen.random_edit(lcg(3), {}))
    local kept = gen.random_edit(function(m, n)
      return n == 10 and 1 or 2 -- every line kept, nothing inserted
    end, { "x", "y", "z" })
    eq({ "x", "y", "z" }, kept)
  end)
end)
