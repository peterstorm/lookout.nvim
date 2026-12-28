-- GitHub answers a GraphQL query with the fields it selects: every one, and no other. This holds a canned answer to
-- that, so a fixture or a builder cannot keep a shape the query it answers has left behind.
--
--   local answer = require("support.graphql_answer")
--   eq({}, answer.drift(query, body.data))   -- { "repository.pullRequest: no closedAt", "…: closed was not asked for" }

local M = {}

---@class support.graphql_answer.Selection
---@field fields table<string, support.graphql_answer.Selection|true>   true: a scalar
---@field on table<string, support.graphql_answer.Selection>            by the type an inline fragment is for

---The fields a document selects. It reads what lookout's documents use: one operation, arguments, fields, inline
---fragments; an alias, a directive or a named fragment raises.
---@param document string
---@return support.graphql_answer.Selection
function M.selection(document)
  local body = assert(document:gsub("%b()", ""):match("^%s*%a+%s+[%w_]+%s*(%b{})%s*$"), "not one operation: " .. document)
  assert(not body:find("[:@]"), "an alias or a directive: " .. document)
  local tokens, k = {}, 1
  for token in body:gsub("%.%.%.", " ... "):gsub("[{}]", " %0 "):gmatch("%S+") do
    tokens[#tokens + 1] = token
  end
  local function braces()
    assert(tokens[k] == "{", "no selection at token " .. k)
    k = k + 1
    local selection = { fields = {}, on = {} }
    while tokens[k] ~= "}" do
      local name = assert(tokens[k], "an open selection")
      k = k + 1
      if name == "..." then
        assert(tokens[k] == "on", "a named fragment")
        k = k + 2
        selection.on[tokens[k - 1]] = braces()
      else
        selection.fields[name] = tokens[k] == "{" and braces() or true
      end
    end
    k = k + 1
    return selection
  end
  return braces()
end

---Where `data` is not what GitHub answers `document`: a selected field it lacks, a field nothing selects. A null object
---and an empty list have nothing below them to compare.
---@param document string
---@param data table
---@return string[] drift   sorted
function M.drift(document, data)
  local found = {}
  local function compare(selection, value, path)
    if value == vim.NIL then
      return
    elseif type(value) ~= "table" then
      found[path .. ": not an object"] = true
      return
    elseif vim.islist(value) and (#value > 0 or next(value) == nil) then
      for _, item in ipairs(value) do
        compare(selection, item, path .. "[]")
      end
      return
    end
    local fields = vim.deepcopy(selection.fields)
    for name, on in pairs(selection.on) do
      if value.__typename == name then
        fields = vim.tbl_extend("error", fields, on.fields)
      end
    end
    for name, below in pairs(fields) do
      if value[name] == nil then
        found[("%s: no %s"):format(path, name)] = true
      elseif below ~= true then
        compare(below, value[name], (path == "data" and "" or path .. ".") .. name)
      end
    end
    for name in pairs(value) do
      if fields[name] == nil then
        found[("%s: %s was not asked for"):format(path, name)] = true
      end
    end
  end
  compare(M.selection(document), data, "data")
  local out = vim.tbl_keys(found)
  table.sort(out)
  return out
end

return M
