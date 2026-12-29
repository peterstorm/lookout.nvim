-- Every operation an error can name has words in core/op_words.lua, and every words' operation exists: read from the
-- source's tokens (tests/architecture/source.lua), so an operation added without words fails here and not in front of a
-- user.
--
-- An operation is a string literal that is
--   * the value of a field `op`, or of a field of a table named OP;
--   * the argument for a parameter named `op`, in a call of a function lookout declares: the file's own local
--     function, else an exported one (M.name).
-- A name put together from parts would hide from this, so none may be, but for core/gitcmd's "gitcmd." .. op.

local source = require("architecture.source")
local op_words = require("lookout.core.op_words")

---Where `op` is no error's operation.
local OTHER_OPS = {
  ["lua/lookout/shell/review_keys.lua"] = true, -- which of its register functions was called
}

---@param tok arch.Token?
---@param value string
local function is_op(tok, value)
  return tok ~= nil and tok.type == "op" and tok.value == value
end

---The position of the parameter `op` of each function a file declares: false for a local one without it.
---@param tokens arch.Token[]
---@return table<string, integer|false> own, table<string, integer> exported
local function declared(tokens)
  local own, exported = {}, {}
  for k, tok in ipairs(tokens) do
    if tok.type == "name" and tok.value == "function" and tokens[k + 1].type == "name" then
      local open = k + 1
      while not is_op(tokens[open], "(") do
        open = open + 1
      end
      local at, n, j = false, 1, open + 1
      while not is_op(tokens[j], ")") do
        at = tokens[j].value == "op" and n or at
        n = n + (is_op(tokens[j], ",") and 1 or 0)
        j = j + 1
      end
      local name = tokens[open - 1].value
      if open == k + 2 then
        own[name] = at
      elseif at then
        exported[name] = at
      end
    end
  end
  return own, exported
end

---The index of the first token of argument `n` of the call opening at `open`; nil when a function or the call's end
---comes first (lookout passes an op before any function).
---@param tokens arch.Token[]
---@param open integer
---@param n integer
---@return integer?
local function argument(tokens, open, n)
  local depth, at = 0, 1
  for j = open + 1, #tokens do
    local tok = tokens[j]
    if at == n then
      return j
    elseif tok.value == "function" or (depth == 0 and is_op(tok, ")")) then
      return nil
    elseif is_op(tok, "(") or is_op(tok, "{") or is_op(tok, "[") then
      depth = depth + 1
    elseif is_op(tok, ")") or is_op(tok, "}") or is_op(tok, "]") then
      depth = depth - 1
    elseif depth == 0 and is_op(tok, ",") then
      at = at + 1
    end
  end
end

---Every operation in the files' source, and every one put together from parts, each with where it is written.
---@param files table<string, string>  path → source
---@return table<string, string> ops, table<string, string> built
local function operations(files)
  local tokens, own, exported = {}, {}, {}
  for rel, src in pairs(files) do
    tokens[rel] = source.tokenize(src)
    local theirs
    own[rel], theirs = declared(tokens[rel])
    exported = vim.tbl_extend("force", exported, theirs)
  end
  local ops, built = {}, {}
  for rel, toks in pairs(tokens) do
    local function take(k)
      local tok = toks[k]
      if tok and tok.type == "string" then
        local into = is_op(toks[k + 1], "..") and built or ops
        into[tok.value] = ("%s:%d"):format(rel, tok.line)
      end
    end
    for k, tok in ipairs(toks) do
      if tok.type == "name" and is_op(toks[k + 1], "=") and tok.value == "op" then
        take(k + 2)
      elseif tok.type == "name" and is_op(toks[k + 1], "=") and tok.value == "OP" then
        local j = k + 3
        while not is_op(toks[j], "}") do
          take(j)
          j = j + 1
        end
      elseif tok.type == "name" and is_op(toks[k + 1], "(") then
        local dotted = is_op(toks[k - 1], ".")
        local at = not dotted and own[rel][tok.value]
        if dotted or own[rel][tok.value] == nil then
          at = exported[tok.value]
        end
        local arg = at and argument(toks, k + 1, at)
        if arg then
          take(arg)
        end
      end
    end
  end
  return ops, built
end

local function shipped()
  local files = {}
  for _, rel in ipairs(source.files("")) do
    if not OTHER_OPS[rel] then
      files[rel] = source.read(rel)
    end
  end
  return files
end

describe("the words of every operation (core/op_words)", function()
  it("reads an operation from a field, an OP table, a file's own function and an exported one", function()
    local ops, built = operations({
      ["a.lua"] = [[
        local function failed(op, detail) return { op = op, detail = detail } end
        local function other(detail) return detail end
        function M.effect(log, op) end
        local OP = { one = "table.one", two = "table.two" }
        return failed("own", "a detail"), other("no op"), { op = "field" }
      ]],
      ["b.lua"] = [[
        local function failed(detail) return detail end
        local effect = async.effect
        async.effect(f(1, { 2 }), "dotted")
        effect(log, "aliased")
        async.effect(log, "part." .. name)
        return failed("no op either")
      ]],
    })
    eq({ "aliased", "dotted", "field", "own", "table.one", "table.two" }, require("support.sorted").keys(ops))
    eq({ "part." }, vim.tbl_keys(built))
  end)

  it("no operation is without words", function()
    local without = {}
    for op, where in pairs(operations(shipped())) do
      if not op_words.of(op) then
        without[#without + 1] = ("%s (%s)"):format(op, where)
      end
    end
    eq({}, without, "add its words to lua/lookout/core/op_words.lua")
  end)

  it("no words are of an operation lookout does not have", function()
    local ops, unused = operations(shipped()), {}
    for op in pairs(op_words.WORDS) do
      if not ops[op] then
        unused[#unused + 1] = op
      end
    end
    eq({}, unused)
  end)

  it("no operation's name is put together from parts, but for core/gitcmd's", function()
    local _, built = operations(shipped())
    eq({ "gitcmd." }, vim.tbl_keys(built), vim.inspect(built))
  end)
end)
