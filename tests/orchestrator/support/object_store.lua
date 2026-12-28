-- A fake ObjectStore (lookout.ObjectStore) for the orchestrator specs, and the Session facts the real
-- one is built over.
--
--   local fake_objects = require("orchestrator.support.object_store")
--   local o = fake_objects.new({ answers = { show = function(rev, path) return ok({ "a" }) end } })
--   o:reads(need).show(sha(1), "a.lua", cb)
--   eq({ { kind = "pr", pr = 7 } }, o.needs); eq({ { name = "show", args = { sha(1), "a.lua" } } }, o.calls)
--
-- One seam replaces the hand-built fakes of review_spec, reviewed_spec, comments_spec, branch_review_spec,
-- interdiff_spec and hunk_cache_spec (round-2 review, s21 and s22 architecture-tech-lead-1):
--   * reads(need) records a copy of the need in `needs` and answers every lookout.ObjectReads method. Each
--     read records { name, args } (a copy of its arguments before the callback) in `calls`, then answers
--     `answers[name]` or else `defaults[name]`: a function of the read's arguments returning a Result, or
--     a Result itself. A read with neither raises at the call, naming the read.
--   * An answer is worked out at the read (an answer that raises raises there, as an adapter defect would)
--     and delivered: at once; or, while `hold` is set, when release() runs (release answers everything
--     held, including reads made while it runs); or through `defer(name, deliver)` when a spec sets one
--     (a scheduler, vim.schedule).
--   * read_objects(need, read, cb) records the need in `read_objects_needs` and runs read(cb); pin records in `pins`,
--     and its lease in `released` each time it is called; pinned(n) says whether a pin of PR n is not let go yet.
--   * As the real one, it raises on a need core/object_need did not build and on a read without its callback.
--     tests/orchestrator/fake_objects_spec.lua holds the two to the same calls.
-- facts(root) is the Session facts object_store_spec and history_spec built by hand (github origin
-- o/r, main checked out and the default branch, no remotes).

local M = {}

---How many arguments each read takes before its callback (lookout.ObjectReads).
M.ARITY = { show = 2, diff = 4, diff_files = 2, log = 2, merge_base = 2, rev_list_count = 2, is_ancestor = 2, check_attr = 2, blame_line = 4 }

---Session facts for a repository at `root` whose origin is github.com/o/r.
---@param root string
---@return table
function M.facts(root)
  return {
    toplevel = root,
    common_dir = root .. "/.git",
    head = { kind = "branch", name = "main" },
    remotes = {},
    remote_heads = {},
    github = { reason = "origin", repo = { host = "github.com", owner = "o", name = "r" }, fetch = { kind = "remote", remote = "origin" } },
    default_branch = "main",
  }
end

---@class orchestrator.support.FakeObjectsOpts
---@field answers table<string, any>?    per read: fun(...): Result, or a Result
---@field defaults table<string, any>?   used when `answers` has none for a read
---@field hold boolean?
---@field defer fun(name: string, deliver: fun())?

---@param opts orchestrator.support.FakeObjectsOpts?
function M.new(opts)
  opts = opts or {}
  local o = {
    needs = {}, ---@type lookout.ObjectNeed[]
    calls = {}, ---@type { name: string, args: any[] }[]
    read_objects_needs = {},
    pins = {},
    released = {},
    answers = opts.answers or {},
    defaults = opts.defaults or {},
    hold = opts.hold or false,
    held = {}, ---@type fun()[]
    defer = opts.defer,
  }

  local holds = {} ---@type table<integer, integer>  PR -> its pins not let go

  ---@param need any
  local function check_need(need)
    if type(need) ~= "table" or not vim.list_contains({ "pr", "oids", "pr_oids" }, need.kind) then
      error("fake ObjectStore: not an ObjectNeed: " .. vim.inspect(need), 3)
    end
  end

  local function answer_for(name)
    local a = o.answers[name]
    if a == nil then
      a = o.defaults[name]
    end
    return a
  end

  local function read(name, arity)
    return function(...)
      local all = { ... }
      local args = {}
      for i = 1, arity do
        args[i] = all[i]
      end
      local cb = all[arity + 1]
      if type(cb) ~= "function" then
        error(("fake ObjectStore: %s: argument %d must be the callback"):format(name, arity + 1), 2)
      end
      if answer_for(name) == nil then
        error("fake ObjectStore: no answer for the read " .. name, 2)
      end
      o.calls[#o.calls + 1] = { name = name, args = vim.deepcopy(args) }
      local a = answer_for(name)
      local r ---@type any
      if vim.is_callable(a) then
        r = a(unpack(args, 1, arity))
      else
        r = vim.deepcopy(a)
      end
      local function deliver()
        cb(r)
      end
      if o.defer then
        o.defer(name, deliver)
      elseif o.hold then
        o.held[#o.held + 1] = deliver
      else
        deliver()
      end
    end
  end

  ---Answers every held read, in order, and any read made while it runs.
  function o.release()
    while #o.held > 0 do
      table.remove(o.held, 1)()
    end
  end

  ---The recorded reads named `name`.
  function o.named(name)
    return vim.tbl_filter(function(c)
      return c.name == name
    end, o.calls)
  end

  function o.count(name)
    return #o.named(name)
  end

  function o:reads(need)
    check_need(need)
    o.needs[#o.needs + 1] = vim.deepcopy(need)
    local reads = {}
    for name, arity in pairs(M.ARITY) do
      reads[name] = read(name, arity)
    end
    return reads
  end

  function o:read_objects(need, run, cb)
    o.read_objects_needs[#o.read_objects_needs + 1] = vim.deepcopy(need)
    run(cb)
  end

  function o:pin(need)
    check_need(need)
    o.pins[#o.pins + 1] = need
    local pr, held = need.pr, true
    if pr then
      holds[pr] = (holds[pr] or 0) + 1
    end
    return function()
      o.released[#o.released + 1] = need
      if pr and held then
        holds[pr] = holds[pr] - 1
      end
      held = false
    end
  end

  function o:pinned(n)
    return (holds[n] or 0) > 0
  end

  return o
end

return M
