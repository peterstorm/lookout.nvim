-- tests/core/support/graphql: the checks and random inputs of the one GraphQL call encoding (AD-8,
-- OWN-2), shared by gh_query_spec (the read documents) and gh_mutation_spec (the mutations).
--
--   local gq = require("core.support.graphql")
--   local raises = gq.raiser(function() return require("lookout.core.gh_query") end)
--   local body = gq.body_of(req)
--   gq.assert_fields(body.query, { "number", "title" }, "the PR detail")
--
-- One copy replaces the two the round-2 review found (s14 architecture-tech-lead-2, code-simplifier-2):
-- ENCODING_CASES, body_of, raises (now raiser(load), which binds the module under test), has_word,
-- assert_fields, declared, balanced, sorted_keys, any_string and host (gh_mutation_spec's any_host).

local M = {}

---Strings gh or a shell would read as something else: a file read (@), a typed value (-F coerces true,
---123 and null), a flag, nothing.
M.ENCODING_CASES = { "@/etc/hostname", "@x", "true", "123", "null", "-F", "--input", "" }

---The stdin body, decoded with JSON null as nil.
---@param req { argv: string[], stdin: string }
---@return { query: string, variables: table, operationName: string }
function M.body_of(req)
  truthy(type(req.stdin) == "string", "stdin is a string: " .. vim.inspect(req))
  return vim.json.decode(req.stdin, { luanil = { object = true, array = true } })
end

---A `raises(fn, needle)` for the module `load()` answers: it asserts fn(module) raises with `needle` in
---the message. The module loads outside the guarded call, so a missing module fails the test instead of
---passing it.
---@param load fun(): table
---@return fun(fn: fun(module: table), needle: string)
function M.raiser(load)
  return function(fn, needle)
    local module = load()
    local ok, e = pcall(fn, module)
    truthy(not ok, "expected a raise containing " .. needle)
    truthy(tostring(e):find(needle, 1, true), ("expected %q in: %s"):format(needle, tostring(e)))
  end
end

---The query has `name` as a whole word (a field, an argument or a type).
---@param query string
---@param name string
---@return boolean
function M.has_word(query, name)
  return query:find("%f[%w_]" .. vim.pesc(name) .. "%f[^%w_]") ~= nil
end

---Asserts the query has each of `fields` as a whole word.
---@param query string
---@param fields string[]
---@param what string
function M.assert_fields(query, fields, what)
  for _, f in ipairs(fields) do
    truthy(M.has_word(query, f), ("%s asks for %s:\n%s"):format(what, f, query))
  end
end

---The `$variables` a document declares in its operation header, sorted.
---@param query string
---@return string[]
function M.declared(query)
  local header = query:match("^%s*%a+%s+[%w_]+%s*(%b())") or "()"
  local names = {}
  for v in header:gmatch("%$([%w_]+)") do
    names[#names + 1] = v
  end
  table.sort(names)
  return names
end

---Whether every brace and parenthesis in the query closes, in order.
---@param query string
---@return boolean
function M.balanced(query)
  local depth = 0
  for c in query:gmatch("[{}()]") do
    depth = depth + ((c == "{" or c == "(") and 1 or -1)
    if depth < 0 then
      return false
    end
  end
  return depth == 0
end

---@param t table
---@return string[]
function M.sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

-- Random inputs ---------------------------------------------------------------------------------------------

---Any byte string, often one of the encoding cases.
---@param rand fun(m: integer, n: integer): integer
---@return string
function M.any_string(rand)
  if rand(1, 3) == 1 then
    return M.ENCODING_CASES[rand(1, #M.ENCODING_CASES)]
  end
  local out = {}
  for i = 1, rand(0, 24) do
    out[i] = string.char(rand(0, 255))
  end
  return table.concat(out)
end

local HOST_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789.-"

---A host gh accepts: a lowercase letter, then up to 19 of [a-z0-9.-].
---@param rand fun(m: integer, n: integer): integer
---@return string
function M.host(rand)
  local out = { string.char(rand(97, 122)) }
  for i = 2, rand(1, 20) do
    local k = rand(1, #HOST_CHARS)
    out[i] = HOST_CHARS:sub(k, k)
  end
  return table.concat(out)
end

return M
