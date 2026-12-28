-- tests/support/lua_lexer.lua: the lexical reading every static scan stands on. What masking and the architecture
-- scans make of it is source_scan_spec's and architecture/source_spec's.
local lexer = require("support.lua_lexer")

---The pieces of `src` as "type:text".
local function pieces(src)
  return vim.tbl_map(function(p)
    return ("%s:%s"):format(p.type, src:sub(p.from, p.to))
  end, lexer.pieces(src))
end

local function values(src)
  return vim.tbl_map(function(t)
    return t.value
  end, lexer.tokens(src))
end

describe("support.lua_lexer", function()
  it("cuts a source into its spaces, comments, strings, names and operators", function()
    eq({ "name:x", "op:==", "string:'a -- b'", "op:..", "name:y2", "space: ", "comment:-- z", "space:\n" }, pieces("x=='a -- b'..y2 -- z\n"))
    eq({ "comment:--[[ a\n]]", "string:[=[ ]] ]=]", "op:[", "op:-", "name:1", "op:]" }, pieces("--[[ a\n]][=[ ]] ]=][-1]"))
  end)

  it("a string's value is what it holds", function()
    eq({ 'a"b\n\\', "c\nd", "e\\n", "it's" }, values([==['a\"b\n\\' "c\
d" [[
e\n]] "it's"]==]))
  end)

  it("ends a quoted string left open at the line break, and a long bracket left open with the source", function()
    eq({ "x", "=", "open", "y" }, values('x = "open\ny'))
    eq({ "x", "=", " a\n]" }, values("x = [=[ a\n]"))
    eq({ "x" }, values("x --[[ a\n]"))
    eq({ "x", "a" }, values("x 'a"))
    eq({ "x", "a\\" }, values("x 'a\\"))
  end)

  it("property: the pieces of any mix of Lua's lexical forms are all of it, in order, none empty; each token stands on its line", function()
    local forms = { "x", " ", "\n", "-", "--", "--[[", "]]", "--[=[", "]=]", "[", "[[", "[=[", '"', "'", "\\", "=", ".." }
    property(function(rand)
      local out = {}
      for i = 1, rand(0, 40) do
        out[i] = forms[rand(1, #forms)]
      end
      return table.concat(out)
    end, function(src)
      local at, line_at = 1, {}
      for _, p in ipairs(lexer.pieces(src)) do
        eq(at, p.from)
        truthy(p.to >= p.from and p.to <= #src, vim.inspect(p))
        if p.type == "string" then
          truthy(p.body_from > p.from and p.body_to <= p.to and p.body_to >= p.body_from - 1, vim.inspect(p))
        end
        if p.type ~= "space" and p.type ~= "comment" then
          line_at[#line_at + 1] = #vim.split(src:sub(1, p.from), "\n", { plain = true })
        end
        at = p.to + 1
      end
      eq(#src + 1, at)
      eq(line_at, vim.tbl_map(function(t)
        return t.line
      end, lexer.tokens(src)))
    end)
  end)
end)
