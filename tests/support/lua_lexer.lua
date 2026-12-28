-- Lua source read lexically, for the static scans: the one place that knows where a comment, a string, a name and an
-- operator end. support/source_scan masks by it; tests/architecture/source reads requires and accesses from its tokens.
--
--   local lexer = require("support.lua_lexer")
--   for _, p in ipairs(lexer.pieces(src)) do … src:sub(p.from, p.to) … end    -- all of src, in order
--   for _, t in ipairs(lexer.tokens(src)) do … t.type, t.value, t.line … end  -- its names, strings and operators
--
-- It reads `--` line comments, `--[=*[ ... ]=*]` long comments, quoted strings with backslash escapes (an escaped
-- newline continues the string), `[=*[ ... ]=*]` long strings, names (a number is one) and operators. A quoted string
-- left open ends at the line break, as Lua reads it, so the next line is code again; a long bracket left open runs to
-- the end of the source.

local M = {}

---@class support.lua_lexer.Piece
---@field type "space"|"comment"|"string"|"name"|"op"
---@field from integer       its first byte
---@field to integer         its last
---@field body_from integer? a string's contents, without its delimiters (body_to < body_from: none)
---@field body_to integer?
---@field long boolean?      a long comment or a long string

---@class support.lua_lexer.Token
---@field type "name"|"string"|"op"
---@field value string   a string's is what it holds: simple escapes decoded, a long one's first line break dropped
---@field line integer   where it starts

local MULTI_OPS = { "...", "..", "::", "==", "~=", "<=", ">=" }
local SHORT_ESCAPES = { n = "\n", t = "\t", r = "\r", a = "\a", b = "\b", f = "\f", v = "\v" }

---The long bracket opening at `at`: where its contents start, where they end and where it closes; nil when none does.
---@param src string
---@param at integer
---@return integer? body_from, integer? body_to, integer? to
local function long_bracket(src, at)
  local level = src:match("^%[(=*)%[", at)
  if not level then
    return nil
  end
  local body = at + #level + 2
  local close, to = src:find("]" .. level .. "]", body, true)
  return body, (close or #src + 1) - 1, to or #src
end

---Where the quoted string opening at `at` stops: at its closing quote, or before an unescaped line break.
---@param src string
---@param at integer
---@return integer body_to, integer to
local function quoted(src, at)
  local quote, i = src:sub(at, at), at + 1
  while i <= #src do
    local c = src:sub(i, i)
    if c == quote then
      return i - 1, i
    elseif c == "\n" then
      return i - 1, i - 1
    end
    i = i + (c == "\\" and 2 or 1)
  end
  return #src, #src
end

---The piece of `src` starting at `at`.
---@param src string
---@param at integer
---@return support.lua_lexer.Piece
local function piece(src, at)
  local c = src:sub(at, at)
  if c:find("%s") then
    return { type = "space", from = at, to = src:find("%S", at) and src:find("%S", at) - 1 or #src }
  elseif src:sub(at, at + 1) == "--" then
    local _, _, to = long_bracket(src, at + 2)
    return { type = "comment", from = at, to = to or (src:find("\n", at, true) or #src + 1) - 1, long = to ~= nil }
  elseif c == '"' or c == "'" then
    local body_to, to = quoted(src, at)
    return { type = "string", from = at, to = to, body_from = at + 1, body_to = body_to, long = false }
  end
  local body_from, body_to, to = long_bracket(src, at)
  if body_from then
    return { type = "string", from = at, to = to, body_from = body_from, body_to = body_to, long = true }
  end
  local word = src:match("^[%w_]+", at)
  if word then
    return { type = "name", from = at, to = at + #word - 1 }
  end
  for _, op in ipairs(MULTI_OPS) do
    if src:sub(at, at + #op - 1) == op then
      return { type = "op", from = at, to = at + #op - 1 }
    end
  end
  return { type = "op", from = at, to = at }
end

---`src` cut into pieces, in order: together they are all of it.
---@param src string
---@return support.lua_lexer.Piece[]
function M.pieces(src)
  local pieces, at = {}, 1
  while at <= #src do
    pieces[#pieces + 1] = piece(src, at)
    at = pieces[#pieces].to + 1
  end
  return pieces
end

---@param src string
---@param p support.lua_lexer.Piece
---@return string
local function value_of(src, p)
  if p.type ~= "string" then
    return src:sub(p.from, p.to)
  end
  local body = src:sub(p.body_from, p.body_to)
  if p.long then
    return (body:gsub("^\n", ""))
  end
  return (body:gsub("\\(.)", function(c)
    return SHORT_ESCAPES[c] or c
  end))
end

---The names, strings and operators of `src`, in order.
---@param src string
---@return support.lua_lexer.Token[]
function M.tokens(src)
  local tokens, line = {}, 1
  for _, p in ipairs(M.pieces(src)) do
    if p.type ~= "space" and p.type ~= "comment" then
      tokens[#tokens + 1] = { type = p.type, value = value_of(src, p), line = line }
    end
    local _, breaks = src:sub(p.from, p.to):gsub("\n", "")
    line = line + breaks
  end
  return tokens
end

return M
