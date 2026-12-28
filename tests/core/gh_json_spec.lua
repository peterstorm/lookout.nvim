-- core/gh_json: the readers of gh's JSON that core/gh_parse, core/gh_run, core/gh_mutation and shell/gh share.

local gh_json = require("lookout.core.gh_json")

describe("gh_json", function()
  it("decode reads JSON with a null field absent and a null in a list kept; nil for anything not JSON", function()
    eq({ a = { b = 1 } }, gh_json.decode('{"a":{"b":1},"c":null}'))
    eq({ 1, vim.NIL, 3 }, gh_json.decode("[1,null,3]"))
    for _, bad in ipairs({ "", "not json", "{", "false", 42, vim.NIL }) do
      eq(nil, gh_json.decode(bad), vim.inspect(bad))
    end
  end)

  it("at reads a path through tables, nil where a step is not one", function()
    local v = { data = { review = { id = "PRR_1" }, list = { "x" } } }
    eq("PRR_1", gh_json.at(v, "data", "review", "id"))
    eq("x", gh_json.at(v, "data", "list", 1))
    eq(v, gh_json.at(v))
    eq(nil, gh_json.at(v, "data", "review", "id", "more"))
    eq(nil, gh_json.at(nil, "data"))
    eq(nil, gh_json.at(vim.NIL, "data"))
  end)

  it("is_name holds only a non-empty string; is_integer only a finite whole number", function()
    eq({ true, false, false, false }, { gh_json.is_name("a"), gh_json.is_name(""), gh_json.is_name(1), gh_json.is_name(nil) })
    for _, yes in ipairs({ 0, -3, 1100, 2 ^ 53 }) do
      eq(true, gh_json.is_integer(yes), tostring(yes))
    end
    for _, no in ipairs({ 1.5, math.huge, -math.huge, 0 / 0, "1", vim.NIL }) do
      eq(false, gh_json.is_integer(no), tostring(no))
    end
  end)

  it("clean makes GitHub's text one line without control characters, at any length", function()
    eq("refused because[2J locked", gh_json.clean("refused\nbecause\27[2J\tlocked\r\n"))
    local long = ("x"):rep(1000)
    eq(long, gh_json.clean(long))
  end)

  it("list is a table as it stands, and an empty one for anything else", function()
    eq({ { 1 }, {}, {}, {} }, { gh_json.list({ 1 }), gh_json.list(nil), gh_json.list("x"), gh_json.list(vim.NIL) })
  end)

  it("one_line is clean, at most 300 bytes and never cut inside a character", function()
    eq("a b", gh_json.one_line("a\n b\27"))
    property(function(rand)
      local parts, pool = {}, { "a", "é", "→", "😀", "\n", "\27" }
      for i = 1, rand(0, 250) do
        parts[i] = pool[rand(1, #pool)]
      end
      return table.concat(parts)
    end, function(s)
      local clean, line = gh_json.clean(s), gh_json.one_line(s)
      eq(line, clean:sub(1, #line))
      eq(0, #line == #clean and 0 or vim.str_utf_start(clean, #line + 1), "cut on a character boundary")
      truthy(#line <= 300 and (#line == #clean or #line > 296), "as much as fits: " .. #line)
    end)
  end)
end)
