-- core/gh_json: how lookout reads the JSON gh prints (AD-8). Pure. Every reader of gh's answers uses these, so all
-- read them one way: core/gh_parse (the data), core/gh_run (a run's failure), core/gh_mutation (a mutation's end) and
-- shell/gh.
--   decode               text to values; a null field reads as absent, a null in a list stays vim.NIL
--   at, list             a value inside decoded JSON of any shape, without raising
--   is_name, is_integer  what a name and a whole number are
--   clean, one_line      GitHub's text as one line without control characters, at any length or cut for a log line

local text = require("lookout.core.text")

local M = {}

local DETAIL_MAX = 300

---@param stdout any
---@return any  nil when stdout is not JSON
function M.decode(stdout)
  if type(stdout) ~= "string" then
    return nil
  end
  -- Not luanil.array: a null in a nodes list would become a hole, and ipairs would stop at it,
  -- silently dropping every later record.
  local ok, v = pcall(vim.json.decode, stdout, { luanil = { object = true } })
  return ok and v or nil
end

---The value at `v.k1.k2...`, or nil where a step is not a table.
---@return any
function M.at(v, ...)
  for i = 1, select("#", ...) do
    if type(v) ~= "table" then
      return nil
    end
    v = v[(select(i, ...))]
  end
  return v
end

---@param v any
---@return table
function M.list(v)
  return type(v) == "table" and v or {}
end

---@param v any
---@return boolean
function M.is_name(v)
  return type(v) == "string" and v ~= ""
end

---@param v any
---@return boolean
function M.is_integer(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

---GitHub's text, one line without control characters (core/text), at any length.
---@param s string
---@return string
function M.clean(s)
  return text.single_line(text.sanitize(s))
end

---GitHub text made safe for one log or notification line, at most DETAIL_MAX bytes.
---@param s string
---@return string
function M.one_line(s)
  local line = M.clean(s)
  if #line <= DETAIL_MAX then
    return line
  end
  -- Cut on a character boundary: while the byte after the cut continues a UTF-8 character (0x80..0xBF),
  -- that character straddles the cut, so the cut moves back to just before its lead byte. A whole
  -- character that ends at the cut is kept.
  local cut = DETAIL_MAX
  while cut > 0 and line:byte(cut + 1) >= 0x80 and line:byte(cut + 1) <= 0xBF do
    cut = cut - 1
  end
  return line:sub(1, cut)
end

return M
