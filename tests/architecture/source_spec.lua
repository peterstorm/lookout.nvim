-- tests/architecture/source: the tokenizer and block tracker every architecture rule stands on. A
-- branch that mis-reads a comment, a string or a block boundary would hide a `require` or a process
-- start from dependency_spec and owners_spec, so each branch is pinned here on its own (round-2 review,
-- s13 pr-test-analyzer-1).

local source = require("architecture.source")

---The tokens of `src` as "type:value@line" strings.
local function toks(src)
  return vim.tbl_map(function(t)
    return ("%s:%s@%d"):format(t.type, t.value, t.line)
  end, source.tokenize(src))
end

---The requires of `src` as { name, line, at_load }.
local function reqs(src)
  return vim.tbl_map(function(r)
    return { r.name or "?", r.line, r.at_load }
  end, source.requires(source.tokenize(src)))
end

local function chains(src)
  return vim.tbl_map(function(c)
    return c.chain
  end, source.chains(source.tokenize(src)))
end

describe("architecture.source.tokenize", function()
  it("drops a line comment and a long comment of any level, counting the lines a long comment spans", function()
    eq({ "name:a@1", "name:b@4" }, toks('a -- require("x")\n--[==[ require("y")\n]] still inside\n]==] b'))
    eq({ "name:c@2" }, toks("--[[\n]] c"))
  end)

  it("reads a long string of any level as one string token, its inner closers included", function()
    eq({ "string:x ]] y@1", "name:z@2" }, toks("[==[x ]] y]==]\nz"))
    eq({ "string:a\nb@1", "name:c@2" }, toks("[[a\nb]] c"))
  end)

  it("keeps an escaped quote inside a string and counts an escaped newline", function()
    eq({ 'string:a"require(\'x\')@1', "name:b@1" }, toks('"a\\"require(\'x\')" b'))
    eq({ "string:a\nb@1", "name:c@2" }, toks('"a\\\nb" c'))
    eq({ "string:it's@1" }, toks('"it\'s"'))
  end)

  it("ends an unterminated string at the line break, an unterminated long bracket at the end of the source", function()
    eq({ "string:x require('y')@1", "name:z@2" }, toks("\"x require('y')\nz"))
    eq({ "string:x\nrequire 'y'@1" }, toks("[[x\nrequire 'y'"))
    eq({ "name:a@1" }, toks("a --[[ never closed\nrequire 'y'"))
  end)

  it("reads ..., .. and :: as one operator each", function()
    eq({ "op:...@1", "op:..@1", "op:::@1", "op:.@1" }, toks("... .. :: ."))
  end)
end)

describe("architecture.source.requires", function()
  it("reads every spelling of a literal require, and pcall(require, name)", function()
    eq({
      { "a", 1, true },
      { "b", 2, true },
      { "c", 3, true },
      { "d", 4, true },
      { "e", 5, true },
    }, reqs('require("a")\nrequire "b"\nrequire [[c]]\nrequire \'d\'\nlocal ok = pcall(require, "e")'))
  end)

  it("reads a computed module name as nil, so a scan can refuse it", function()
    eq({ { "?", 1, true }, { "?", 2, true }, { "?", 3, true } }, reqs('require(name)\nrequire("a" .. b)\nlocal r = require'))
  end)

  it("does not read a field or a method named require as a require", function()
    eq({}, reqs('m.require("x")\nobj:require("y")'))
  end)

  it("reads a table key spelled require as a computed require: the scan fails closed on it", function()
    eq({ { "?", 1, true } }, reqs("local t = { require = 1 }"))
  end)

  it("a require inside any function body does not run at load; one in a top-level block does", function()
    local src = table.concat({
      'if x then require("if_block") end',
      'while x do require("while_block") end',
      'for i = 1, 2 do require("for_block") end',
      'repeat require("repeat_block") until x',
      'do require("do_block") end',
      'local function f() require("in_local_function") end',
      'function M.g() if x then require("nested") end end',
      'local h = function() return require("in_lambda") end',
      'if x then local k = function() require("in_if_function") end end',
      'require("after_all_blocks")',
    }, "\n")
    eq({
      { "if_block", 1, true },
      { "while_block", 2, true },
      { "for_block", 3, true },
      { "repeat_block", 4, true },
      { "do_block", 5, true },
      { "in_local_function", 6, false },
      { "nested", 7, false },
      { "in_lambda", 8, false },
      { "in_if_function", 9, false },
      { "after_all_blocks", 10, true },
    }, reqs(src))
  end)

  it("keywords inside comments and strings open and close no block", function()
    local src = 'local s = "function" -- function do\nlocal t = [[end end]]\nrequire("top")'
    eq({ { "top", 3, true } }, reqs(src))
    eq({ { "inside", 1, false }, { "top", 1, true } }, reqs('local f = function() local s = "end" require("inside") end require("top")'))
  end)
end)

describe("architecture.source.alias_members", function()
  it("reads the literals on the alias line and on every ---| line right after it, in order", function()
    local src = table.concat({
      "---@alias demo.Kind",
      '---| "a" | "b"',
      '---| "c"',
      '---| "d" # a trailing comment',
      "local x = 1",
      '---| "not part of it"',
    }, "\n")
    eq({ "a", "b", "c", "d" }, source.alias_members(src, "demo.Kind"))
    eq({ "x", "y" }, source.alias_members('---@alias demo.Inline "x" | "y"\nlocal z', "demo.Inline"))
  end)

  it("stops at the first line that does not continue the union, a blank one or code alike", function()
    eq({ "a" }, source.alias_members('---@alias demo.Kind\n---| "a"\n---@class demo.Other\n---| "b"', "demo.Kind"))
  end)

  it("answers nil for an alias the source does not declare, and never matches a longer name", function()
    eq(nil, source.alias_members('---@alias demo.KindOf\n---| "a"', "demo.Kind"))
    eq(nil, source.alias_members("", "demo.Kind"))
  end)
end)

describe("architecture.source.chains", function()
  it("spells each access rooted at a free name, a literal index as a field and a computed one as [?]", function()
    eq({ "vim.fn.system", "vim.fn.jobstart", "vim.fn[?]", "name", "x", "vim" }, chains('vim.fn.system()\nvim.fn["jobstart"]()\nvim.fn[name]()\nlocal x = vim'))
  end)

  it("skips keywords and fields, so t.vim is not vim", function()
    eq({ "t.vim", "t" }, chains("return t.vim, t"))
  end)
end)
