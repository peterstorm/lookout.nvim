-- core/object_need: the only ObjectNeed constructors (AD-22, AD-27). Pure. An ObjectNeed is never
-- empty: `pr(n)` names a PR whose recorded head and base the ObjectStore refetches; `oids` and
-- `pr_oids` carry at least one full object id, each parsed by core/path, lowercased and without
-- repeats, in a list of their own (the caller's table cannot empty it later). An empty list or an
-- element that is not a full object id is local_failed{op = "object_need"}; a PR number that is not
-- a positive integer is the caller's defect and raises.

local path = require("lookout.core.path")
local result = require("lookout.core.result")

local M = {}

---@param detail string
---@return lookout.Err
local function failed(detail)
  return result.err({ kind = "local_failed", op = "object_need", detail = detail })
end

---The PR number, or a raise naming the caller's defect.
---@param n integer
---@return integer
local function pr_number(n)
  local r = type(n) == "number" and path.pr_number(n) or nil
  if not (r and r.ok) then
    error("object_need: not a PR number: " .. vim.inspect(n), 3)
  end
  return r.value
end

---The list's distinct object ids in first-seen order: non-empty, every one a Sha.
---@param shas lookout.Sha[]
---@return lookout.Result<lookout.Sha[]>
local function distinct_oids(shas)
  if type(shas) ~= "table" then
    return failed("not a list of object ids: " .. vim.inspect(shas))
  elseif #shas == 0 then
    return failed("no object ids to read")
  end
  local oids, seen = {}, {}
  for i = 1, #shas do
    local sha = path.sha(shas[i])
    if not sha.ok then
      return failed(sha.error.detail)
    end
    if not seen[sha.value] then
      seen[sha.value] = true
      oids[#oids + 1] = sha.value
    end
  end
  return result.ok(oids)
end

---@param n integer
---@return lookout.ObjectNeed
function M.pr(n)
  return { kind = "pr", pr = pr_number(n) }
end

---@param shas lookout.Sha[]
---@return lookout.Result<lookout.ObjectNeed>
function M.oids(shas)
  local oids = distinct_oids(shas)
  return oids.ok and result.ok({ kind = "oids", oids = oids.value }) or oids
end

---@param n integer
---@param shas lookout.Sha[]
---@return lookout.Result<lookout.ObjectNeed>
function M.pr_oids(n, shas)
  local pr = pr_number(n)
  local oids = distinct_oids(shas)
  return oids.ok and result.ok({ kind = "pr_oids", pr = pr, oids = oids.value }) or oids
end

return M
