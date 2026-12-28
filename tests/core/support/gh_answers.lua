-- Answers of gh no one would write, and the shape every error built from one has: for the specs of core/gh_parse and
-- core/gh_run.
--   json_value(rand, depth)  random decoded JSON over the names GitHub's answers use
--   NOISE                    texts that are no answer
--   well_formed(e, what)     fails unless `e` is of a kind gh's readers build, with that kind's fields

local M = {}

local OID = ("ab"):rep(20)

---The fields each error kind gh's readers build must carry (T7's deferred advisory: kinds are parsed at
---the gh boundary with every field their describe line reads).
local FIELDS = {
  rate_limited = { reset_at = "number" },
  gh_unauthenticated = { host = "string" },
  pr_not_found = { number = "number" },
  fetch_failed = { from = "string", op = "string", detail = "string" },
}

function M.well_formed(e, what)
  local fields = FIELDS[e and e.kind]
  truthy(fields ~= nil, ("%s: error kind %s outside what gh's readers build"):format(what, vim.inspect(e and e.kind)))
  for k, t in pairs(fields) do
    eq(t, type(e[k]), ("%s: %s.%s"):format(what, e.kind, k))
  end
  if e.kind == "fetch_failed" then
    eq("github", e.from, what .. ": fetch_failed.from")
  end
  local ok, line = pcall(require("lookout.core.result").describe, e)
  truthy(ok, what .. ": describe raised " .. tostring(line))
end

local KEYS = { "data", "repository", "nodes", "login", "number", "state", "oid", "path", "line", "errors", "type", "x" }

---A random JSON value: scalars, null, arrays and objects of bounded depth.
function M.json_value(rand, depth)
  local k = rand(1, depth > 2 and 6 or 8)
  if k == 1 then
    return vim.NIL
  elseif k == 2 then
    return rand(1, 2) == 1
  elseif k == 3 then
    return rand(-3, 2 ^ 31) + (rand(1, 4) == 1 and 0.5 or 0)
  elseif k == 4 then
    local s = { "", "OPEN", "MERGED", "x\27[2J\n", "2026-12-12T16:40:11Z", OID, "../a", "FILE" }
    return s[rand(1, #s)]
  elseif k == 5 or k == 6 then
    return rand(1, 2) == 1 and vim.empty_dict() or {}
  elseif k == 7 then
    local list = {}
    for i = 1, rand(1, 3) do
      list[i] = M.json_value(rand, depth + 1)
    end
    return list
  end
  local obj = {}
  for _ = 1, rand(1, 4) do
    obj[KEYS[rand(1, #KEYS)]] = M.json_value(rand, depth + 1)
  end
  return obj
end

M.NOISE = { "", "null", "[]", "{", '{"data":', "\0\255", "<html>", '"text"', "1e999", '{"data":{"repository":[]}}' }

return M
