-- tests/orchestrator/support/memory_git.lua held to shell/git: any run of ref calls and fetches is answered alike by
-- the fake and by the adapter over a real repository, and leaves the same refs. A failure is compared by its kind, op
-- and source: its detail is git's own words.

local repo = require("support.repo")
require("support.world") -- the real git behind the shim, a hermetic HOME
local answer = require("orchestrator.support.answers").answer
local memory_git = require("orchestrator.support.memory_git")

local REFS = { "refs/lookout/pr/k/1", "refs/lookout/pr/k/2", "refs/lookout/prune/1" }
local PREFIXES = { "refs/lookout/", "refs/lookout/pr/", "refs/lookout/pr/k", "refs/lookout/pr/k/1", "refs/lookout/base/" }

---A repository holding two commits, origin serving two more, and an OID nobody has.
local function objects()
  local r = repo.new()
  local first = r:rev("main")
  local second = r:commit_on(first, { ["a.lua"] = "return 1\n" }, "second", { where = "work" })
  local served = { r:pr_head(1, { files = { ["b.lua"] = "return 2\n" } }), r:pr_head(2, { files = { ["b.lua"] = "return 3\n" } }) }
  return r, { first, second }, served, ("ab"):rep(20)
end

local function comparable(r)
  if r.ok then
    return r
  end
  return { ok = false, kind = r.error.kind, op = r.error.op, from = r.error.from }
end

describe("orchestrator.support.memory_git", function()
  it("property: answers any run of calls as shell/git does, and leaves the same refs", function()
    local r, here, served, nowhere = objects()
    local real = require("lookout.shell.git").new(r.dir, { fetch_ms = 5000, git_ms = 5000 }, function() end, function() end)
    local reached = {} ---@type table<string, true>  each kind of answer the runs came to
    property(40, function(rand)
      local calls = {}
      local function any(list)
        return list[rand(1, #list)]
      end
      for i = 1, rand(3, 7) do
        local ref, oid, old = any(REFS), any(here), any({ here[1], here[2], false })
        local kind = rand(1, 8)
        if kind <= 3 then
          calls[i] = { "update_ref", ref, oid, old or nil, n = 3 }
        elseif kind <= 5 then
          calls[i] = { "delete_ref", ref, oid, n = 2 }
        elseif kind == 6 then
          calls[i] = { "list_refs", any(PREFIXES), n = 1 }
        elseif kind == 7 then
          calls[i] = { "read_ref", ref, n = 1 }
        else
          local specs = { { oid = any(served), ref = REFS[1] } }
          specs[2] = rand(1, 2) == 1 and { oid = any({ served[1], nowhere }), ref = REFS[2] } or nil
          calls[i] = { "fetch", "origin", specs, n = 2 }
        end
      end
      return calls
    end, function(calls)
      for _, ref in ipairs(REFS) do
        r:query({ "update-ref", "-d", ref })
      end
      local fake = memory_git.new({ origin = { [here[1]] = true, [served[1]] = true, [served[2]] = true } })
      calls[#calls + 1] = { "list_refs", "refs/lookout/", n = 1 }
      for i, c in ipairs(calls) do
        local function of(port)
          local args = { unpack(c, 2, c.n + 1) }
          return comparable(answer(function(cb)
            args[c.n + 1] = cb
            port[c[1]](unpack(args, 1, c.n + 1))
          end, c[1]))
        end
        local expected = of(real)
        reached[c[1] .. (expected.ok and (type(expected.value) == "table" and expected.value.moved == false and " lost" or " ok") or " failed")] = true
        eq(expected, of(fake), ("call %d: %s"):format(i, vim.inspect(c)))
      end
    end)
    for _, what in ipairs({ "update_ref ok", "update_ref lost", "delete_ref ok", "delete_ref failed", "fetch ok", "fetch failed", "read_ref ok", "list_refs ok" }) do
      truthy(reached[what], "no run came to " .. what)
    end
  end)

  it("deletes a ref already gone, as the adapter does, whatever it was read at", function()
    local r, here = objects()
    local real = require("lookout.shell.git").new(r.dir, { fetch_ms = 5000, git_ms = 5000 }, function() end, function() end)
    for name, port in pairs({ real = real, fake = memory_git.new() }) do
      eq({ ok = true }, answer(function(cb)
        port.delete_ref(REFS[1], here[1], cb)
      end, name), name)
    end
  end)

  it("answers a method's failure for every call, or for its first argument alone; tells on_call each one and delivers through deliver", function()
    local told, waiting = {}, {}
    local g = memory_git.new({
      on_call = function(...)
        told[#told + 1] = { ... }
      end,
      deliver = function(cb, r)
        waiting[#waiting + 1] = function()
          cb(r)
        end
      end,
    })
    local got = {}
    local function keep(r)
      got[#got + 1] = r
    end
    local down = { kind = "local_failed", op = "read_ref", detail = "git exited 128" }
    g.fail.read_ref = { [REFS[1]] = down }
    g.read_ref(REFS[1], keep)
    g.read_ref(REFS[2], keep)
    g.fail.read_ref = down
    g.read_ref(REFS[2], keep)
    eq({}, got, "nothing before it is delivered")
    for _, hand_over in ipairs(waiting) do
      hand_over()
    end
    eq({ { ok = false, error = down }, { ok = true }, { ok = false, error = down } }, got)
    eq({ { "read_ref", REFS[1] }, { "read_ref", REFS[2] }, { "read_ref", REFS[2] } }, told)
  end)
end)
