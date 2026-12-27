-- Fixtures the matrix specs share (round-2 review, s19 architecture-tech-lead-2 and code-simplifier-5):
-- waiting on one callback answer, and making a fetched object vanish from the local repository.
--
--   local fixtures = require("matrix.support.fixtures")
--   local r = fixtures.answer_of(function(cb) objects:fetch_pr(1, oids, cb) end, "fetch_pr")
--   fixtures.lose_locally(w.r, { "refs/lookout/pr/1" }, w.heads[1])
--
-- Replaces the copies in background_notice, git_write_confinement, object_refetch, stale_work and
-- store_writes. answer_of's copies differed only in their wait (WAIT_MS, 4 * WAIT_MS, 8000 ms): the
-- wait is the third argument. lose_locally's copies differed in shape: git_write_confinement's took one
-- ref and checked nothing, object_refetch's took a list of refs and checked the object was gone. Every
-- caller now names its refs as a list and the object it expects gone, so the precondition is checked
-- everywhere.

local world = require("support.world")

local M = {}

---Runs `start(cb)` and waits on the event loop (up to `ms`, default world.WAIT_MS) for its one answer.
---@param start fun(cb: fun(r: any))
---@param what string   names the answer in a timeout
---@param ms integer?
---@return any
function M.answer_of(start, what, ms)
  local got
  start(function(r)
    got = r
  end)
  return await(function()
    return got
  end, ms or world.WAIT_MS, what)
end

---Deletes `refs` from repository `r` and prunes what only they reached, then checks that commit `oid`
---is really gone locally (fails "precondition: <oid> is gone locally" otherwise).
---@param r lookout.test.Repo
---@param refs string[]
---@param oid string
function M.lose_locally(r, refs, oid)
  for _, ref in ipairs(refs) do
    r:query({ "update-ref", "-d", ref })
  end
  r:query({ "reflog", "expire", "--expire=now", "--all" })
  r:query({ "gc", "--prune=now", "--quiet" })
  local _, code = r:query({ "cat-file", "-e", oid .. "^{commit}" }, { allow_failure = true })
  truthy(code ~= 0, "precondition: " .. oid .. " is gone locally")
end

return M
