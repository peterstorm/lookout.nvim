-- tests/architecture/source: lookout's own Lua read as tokens, for the architecture scans
-- (tests/architecture/*_spec.lua). Loom's linter does not read Lua (AD-9), so the dependency-direction
-- and owner rules are held by reading the source structurally here: comments and string contents never
-- count, a require is read from its tokens (any spelling of the call, and pcall(require, "name")), and an
-- access is read as the whole dotted chain it spells (vim.fn.system, vim.fn["system"]).
--
--   ROOT                  the checkout's root
--   files(dir)            every lua/lookout/<dir>/**/*.lua (dir "" for the whole tree), repo-relative, sorted
--   module_of(rel)        the module name a file is required by ("lookout.shell.git"; init.lua is "lookout")
--   read(rel)             a file's text
--   tokenize(src)         the tokens, comments dropped
--   requires(tokens)      every use of `require`: the literal module it names (nil: a computed name), its
--                         line, and whether it runs when the file loads (outside every function body)
--   chains(tokens)        every access rooted at a free name, as the chain it spells: "vim.fn.system",
--                         "vim.fn[?]" for a computed index, "vim" alone for vim used as a value
--   graph()               module → the literal modules it requires, over the whole tree
--   reachable(g, from)    every module `from` reaches through `g`, itself excluded
--   alias_members(src, name)  the string literals of a LuaLS `---@alias <name>` union: its own line and
--                         each `---|` line right after it (nil when src declares no such alias)

local lexer = require("support.lua_lexer")

local M = {}

M.ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

---@alias arch.Token support.lua_lexer.Token

---@class arch.Require
---@field name string?   the module named by a string literal; nil when the name is computed
---@field line integer
---@field at_load boolean  outside every function body: runs as the file loads

---@class arch.Chain
---@field chain string
---@field line integer

---Lua source → tokens, comments dropped (support/lua_lexer). Numbers come out as names; nothing here reads them.
M.tokenize = lexer.tokens

---@param tok arch.Token?
---@param type string
---@param value string?
---@return boolean
local function is(tok, type, value)
  return tok ~= nil and tok.type == type and (value == nil or tok.value == value)
end

---True when tokens[k] is a name read as a variable: not a field after `.` or a method after `:`.
---@param tokens arch.Token[]
---@param k integer
---@return boolean
local function free(tokens, k)
  return tokens[k].type == "name" and not (is(tokens[k - 1], "op", ".") or is(tokens[k - 1], "op", ":"))
end

---For each token, whether it lies inside a function body. Blocks are read from their keywords: `function`,
---`if`, `do` (alone, or ending a `while`/`for` head) and `repeat` open one; `end` and `until` close it.
---@param tokens arch.Token[]
---@return boolean[]
local function in_function(tokens)
  local stack, inside, functions = {}, {}, 0
  for k, tok in ipairs(tokens) do
    inside[k] = functions > 0
    if free(tokens, k) then
      local v = tok.value
      if v == "function" or v == "if" or v == "do" or v == "repeat" then
        stack[#stack + 1] = v
        functions = functions + (v == "function" and 1 or 0)
      elseif v == "end" or v == "until" then
        local closed = table.remove(stack)
        functions = functions - (closed == "function" and 1 or 0)
      end
    end
  end
  return inside
end

---@param tokens arch.Token[]
---@return arch.Require[]
function M.requires(tokens)
  local inside, found = in_function(tokens), {}
  for k, tok in ipairs(tokens) do
    if free(tokens, k) and tok.value == "require" then
      local nxt = tokens[k + 1]
      local name ---@type string?
      if is(nxt, "string") then
        name = nxt.value -- require "x"
      elseif is(nxt, "op", "(") and is(tokens[k + 2], "string") and is(tokens[k + 3], "op", ")") then
        name = tokens[k + 2].value -- require("x")
      elseif is(tokens[k - 1], "op", "(") and is(tokens[k - 2], "name", "pcall") and is(nxt, "op", ",")
        and is(tokens[k + 2], "string") and is(tokens[k + 3], "op", ")") then
        name = tokens[k + 2].value -- pcall(require, "x")
      end
      found[#found + 1] = { name = name, line = tok.line, at_load = not inside[k] }
    end
  end
  return found
end

local KEYWORDS = {}
for _, w in ipairs({
  "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local",
  "nil", "not", "or", "repeat", "return", "then", "true", "until", "while",
}) do
  KEYWORDS[w] = true
end

---@param tokens arch.Token[]
---@return arch.Chain[]
function M.chains(tokens)
  local found = {}
  for k, tok in ipairs(tokens) do
    if free(tokens, k) and not KEYWORDS[tok.value] then
      local chain, j = tok.value, k + 1
      while true do
        local a, b, c = tokens[j], tokens[j + 1], tokens[j + 2]
        if is(a, "op", ".") and is(b, "name") then
          chain, j = chain .. "." .. b.value, j + 2
        elseif is(a, "op", "[") and is(b, "string") and is(c, "op", "]") then
          chain, j = chain .. "." .. b.value, j + 3
        elseif is(a, "op", "[") then
          chain = chain .. "[?]"
          break
        else
          break
        end
      end
      found[#found + 1] = { chain = chain, line = tok.line }
    end
  end
  return found
end

---@param dir string  under lua/lookout; "" for the whole tree
---@return string[]
function M.files(dir)
  local base = M.ROOT .. "/lua/lookout" .. (dir ~= "" and ("/" .. dir) or "")
  local out = vim.tbl_map(function(f)
    return vim.fs.normalize(f):sub(#M.ROOT + 2)
  end, vim.fn.globpath(base, "**/*.lua", false, true))
  table.sort(out)
  return out
end

---@param rel string  e.g. lua/lookout/shell/git.lua
---@return string
function M.module_of(rel)
  local name = rel:gsub("^lua/", ""):gsub("%.lua$", ""):gsub("/init$", ""):gsub("/", ".")
  return name
end

---@param rel string
---@return string
function M.read(rel)
  local fd = assert(io.open(M.ROOT .. "/" .. rel, "rb"))
  local src = fd:read("*a")
  fd:close()
  return src
end

---module → the literal modules it requires, over every file of lua/lookout.
---@return table<string, string[]>
function M.graph()
  local g = {}
  for _, rel in ipairs(M.files("")) do
    local names = {}
    for _, r in ipairs(M.requires(M.tokenize(M.read(rel)))) do
      names[#names + 1] = r.name
    end
    g[M.module_of(rel)] = names
  end
  return g
end

---Every module `from` reaches through `g` (transitively), `from` itself excluded unless a cycle returns.
---@param g table<string, string[]>
---@param from string
---@return table<string, true>
function M.reachable(g, from)
  local seen, todo = {}, { from }
  while #todo > 0 do
    for _, to in ipairs(g[table.remove(todo)] or {}) do
      if not seen[to] then
        seen[to] = true
        todo[#todo + 1] = to
      end
    end
  end
  return seen
end

---The string literals of the LuaLS union `---@alias <name>` in `src`, in order: those on the alias line
---and on each `---|` continuation line right after it. nil when `src` declares no such alias.
---@param src string
---@param name string  e.g. "lookout.ReviewActionId"
---@return string[]?
function M.alias_members(src, name)
  local lines = vim.split(src, "\n", { plain = true })
  for i, line in ipairs(lines) do
    local rest = line:match("^%-%-%-@alias%s+" .. vim.pesc(name) .. "(.*)$")
    if rest and (rest == "" or rest:match("^%s")) then
      local members, k = {}, i
      repeat
        for literal in rest:gmatch('"([^"]*)"') do
          members[#members + 1] = literal
        end
        k = k + 1
        rest = (lines[k] or ""):match("^%-%-%-|(.*)$")
      until not rest
      return members
    end
  end
  return nil
end

return M
