-- The refs and the fetch of a GitPort (shell/git) in memory, for the orchestrator specs: what the refs hold, which
-- objects are here and which origin serves.
--
--   local g = require("orchestrator.support.memory_git").new()
--   g.refs[REF] = OLD
--   g.update_ref(REF, NEW, OLDER, cb)                     -- ok{ moved = false, now = OLD }
--   g.fail.update_ref = { kind = "local_failed", … }      -- answered from now on
--   g.fail.delete_ref = { [REF] = { … } }                 -- answered for that ref alone (a method's first argument)
--   g.method("on_a_ref", 1, function(oid) return ok(true) end)   -- one more method, recorded, failed and answered alike
--
-- tests/orchestrator/memory_git_spec.lua holds it to the adapter: the same calls on a real repository are answered the
-- same. A spec's own copy had drifted (it refused to delete a ref already gone, which git's adapter answers ok).

local results = require("support.results")
local ok, err = results.ok, results.err

local M = {}

---@class orchestrator.support.MemoryGitOpts
---@field on_call fun(method: string, ...)?                          told each call and its arguments, before it is answered
---@field deliver fun(cb: fun(r: lookout.Result), r: lookout.Result)?  hands an answer over (default: at once)
---@field origin table<string, true>?                                the objects origin serves (default: every one)

---@param opts orchestrator.support.MemoryGitOpts?
function M.new(opts)
  opts = opts or {}
  local deliver = opts.deliver or function(cb, r)
    cb(r)
  end
  local g = {
    refs = {}, ---@type table<string, string>
    objects = {}, ---@type table<string, true>
    origin = opts.origin,
    fail = {}, ---@type table<string, lookout.Error|table<string, lookout.Error>>
  }

  ---Adds the method `name` of `arity` arguments before its callback: `answer` of them, unless `fail` has its error.
  ---@param name string
  ---@param arity integer
  ---@param answer fun(...): lookout.Result
  function g.method(name, arity, answer)
    g[name] = function(...)
      local args = { ... }
      local cb = args[arity + 1]
      if opts.on_call then
        opts.on_call(name, unpack(args, 1, arity))
      end
      local failure = g.fail[name]
      if failure and failure.kind == nil then
        failure = failure[args[1]]
      end
      deliver(cb, failure and err(failure) or answer(unpack(args, 1, arity)))
    end
  end

  ---What fetching `specs` does: every object lands with its ref, or none does when origin lacks one.
  ---@param specs lookout.FetchSpec[]
  ---@return lookout.Result<nil>
  function g.serve(specs)
    for _, s in ipairs(specs) do
      if g.origin and not g.origin[s.oid] then
        return err({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "upload-pack: not our ref " .. s.oid })
      end
    end
    for _, s in ipairs(specs) do
      g.objects[s.oid] = true
      g.refs[s.ref] = s.oid
    end
    return ok(nil)
  end

  g.method("fetch", 2, function(_, specs)
    return g.serve(specs)
  end)

  g.method("read_ref", 1, function(ref)
    return ok(g.refs[ref])
  end)

  ---The refs under `prefix`, or the one it names in full, as git for-each-ref matches: whole path components.
  g.method("list_refs", 1, function(prefix)
    local under = vim.endswith(prefix, "/") and prefix or prefix .. "/"
    local entries = {}
    for ref, oid in pairs(g.refs) do
      if ref == prefix or vim.startswith(ref, under) then
        entries[#entries + 1] = { ref = ref, oid = oid }
      end
    end
    table.sort(entries, function(a, b)
      return a.ref < b.ref
    end)
    return ok(entries)
  end)

  ---Moves `ref` if it is at `old` (nil: if there is none), else answers what it is at.
  g.method("update_ref", 3, function(ref, new, old)
    if g.refs[ref] ~= old then
      return ok({ moved = false, now = g.refs[ref] })
    end
    g.refs[ref] = new
    return ok({ moved = true })
  end)

  ---Deletes `ref` if it is at `old`; one already gone is deleted.
  g.method("delete_ref", 2, function(ref, old)
    if g.refs[ref] ~= nil and g.refs[ref] ~= old then
      return err({ kind = "local_failed", op = "delete_ref", detail = "cannot lock ref " .. ref })
    end
    g.refs[ref] = nil
    return ok(nil)
  end)

  return g
end

return M
