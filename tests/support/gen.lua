-- Random file contents and random edits of them, for property specs (`property(gen, prop)` hands gen a
-- seeded `rand(m, n)`). Each call draws from `rand` in a fixed order, so a seed reproduces the same case.
--
--   local gen = require("support.gen")
--   local old = gen.random_lines(rand, { min = 1, max = 14 })
--   local new = gen.random_edit(rand, old, { rewrite = "rewritten ", non_empty = true })
--
-- One contract replaces the per-spec copies (round-2 review, SUP rows of s13 and s15). Each old call maps
-- to the call below with the same draws from `rand`, so a seed still produces the same cases:
--   random_lines(rand, max)       notes_spec, anchor_spec:     random_lines(rand, { min = 1, max = max })
--                                 inline_spec, file_pane_spec: random_lines(rand, { max = max,
--                                                                alphabet = gen.ALPHABETS.assignments })
--                                 drift_spec:                  random_lines(rand, { max = max,
--                                                                alphabet = gen.ALPHABETS.letters })
--                                 branch_review_spec:          random_lines(rand, { min = 1, max = max,
--                                                                alphabet = gen.ALPHABETS.branch })
--   random_lines(rand, min, max)  mapping_spec:                random_lines(rand, { min = min, max = max })
--                                 drafts_spec:                 random_lines(rand, { min = min, max = max,
--                                                                alphabet = gen.ALPHABETS.words })
--   random_edit(rand, lines)      notes_spec, anchor_spec:     random_edit(rand, lines)
--                                 mapping_spec:                random_edit(rand, lines, { non_empty = true })
--                                 drafts_spec:                 random_edit(rand, lines, { rewrite = "rewritten " })
--                                 branch_review_spec:          random_edit(rand, lines, { numbered_inserts = true,
--                                                                non_empty = true })
-- acceptance/mapping_spec's random_edit(rand, n, density) draws a different shape (fates and inserts per
-- line) and is not this.

local M = {}

---The line alphabets the copies drew from, by name.
M.ALPHABETS = {
  default = { "a", "b", "end", "", "}" },
  assignments = { "a", "b", "local x = 1", "local x = 2", "end", "" },
  letters = { "a", "b", "c", "end", "" },
  words = { "a", "b", "end", "", "}", "local x = 1", "`tick`", "  indented" },
  branch = { "a", "b", "end", "", "}", "x = 1" },
}

---@alias support.gen.Rand fun(m: integer, n: integer): integer

---@class support.gen.LinesOpts
---@field max integer           the most lines
---@field min integer?          the fewest lines (default 0)
---@field alphabet string[]?    the lines to draw from (default ALPHABETS.default)

---Between `min` and `max` lines, each drawn from the alphabet: one draw for the count, then one per line.
---@param rand support.gen.Rand
---@param opts support.gen.LinesOpts
---@return string[]
function M.random_lines(rand, opts)
  assert(type(opts) == "table" and type(opts.max) == "number", "random_lines needs opts.max")
  local alphabet = opts.alphabet or M.ALPHABETS.default
  local lines = {}
  for i = 1, rand(opts.min or 0, opts.max) do
    lines[i] = alphabet[rand(1, #alphabet)]
  end
  return lines
end

---@class support.gen.EditOpts
---@field rewrite string?            the prefix of a rewritten line, followed by 1-3 (default "local ")
---@field numbered_inserts boolean?  an inserted line is "inserted 1" or "inserted 2" (one more draw)
---@field non_empty boolean?         an edit that removed every line answers { "" }

---A random edit of `lines`: each line is kept (6 in 10), rewritten (2 in 10) or deleted (2 in 10), and a
---line is inserted after it 1 time in 6.
---@param rand support.gen.Rand
---@param lines string[]
---@param opts support.gen.EditOpts?
---@return string[]
function M.random_edit(rand, lines, opts)
  opts = opts or {}
  local rewrite = opts.rewrite or "local "
  local out = {}
  for _, line in ipairs(lines) do
    local roll = rand(1, 10)
    if roll <= 6 then
      out[#out + 1] = line
    elseif roll <= 8 then
      out[#out + 1] = rewrite .. rand(1, 3)
    end
    if rand(1, 6) == 1 then
      out[#out + 1] = opts.numbered_inserts and ("inserted " .. rand(1, 2)) or "inserted"
    end
  end
  if opts.non_empty and #out == 0 then
    out[1] = ""
  end
  return out
end

return M
