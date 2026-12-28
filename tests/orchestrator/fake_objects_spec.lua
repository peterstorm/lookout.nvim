-- tests/orchestrator/support/object_store.lua, the fake ObjectStore the orchestrator specs run over, held to the real
-- one (orchestrator/object_store over memory_git): both take the same calls, refuse the same ones and count their pins
-- alike. What only the real one does (fetching what is missing, logging, pruning) is object_store_spec's.

local need = require("lookout.core.object_need")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha
local answer = require("orchestrator.support.answers").answer
local fake_objects = require("orchestrator.support.object_store")
local raises = require("core.support.contract").raises

require("support.world") -- fresh lookout modules per case

---What each read is asked, up to its callback.
local ARGS = {
  show = { sha(1), "a.lua" },
  diff = { sha(1), sha(2), { "a.lua" }, 3 },
  diff_files = { sha(1), sha(2) },
  log = { sha(1), { max_count = 1 } },
  merge_base = { sha(1), sha(2) },
  rev_list_count = { sha(1), sha(2) },
  is_ancestor = { sha(1), sha(2) },
  check_attr = { sha(1), { "a.lua" } },
  blame_line = { sha(1), "a.lua", 3, { "one" } },
}

---Both stores, every read answering `answers[name]` of the arguments it was given.
---@param answers table<string, fun(...): lookout.Result>
---@return table<string, table>
local function stores(answers)
  local git = require("orchestrator.support.memory_git").new()
  for name, args in pairs(ARGS) do
    git.method(name, #args, answers[name])
  end
  return {
    real = require("lookout.orchestrator.object_store").new(fake_objects.facts("/repo"), {
      git = git,
      shared = require("lookout.shell.ports").repo_share(),
      background = function() end,
      log = function() end,
    }),
    fake = fake_objects.new({ answers = answers }),
  }
end

local function echoing()
  local answers = {}
  for name, args in pairs(ARGS) do
    answers[name] = function(...)
      return ok({ name, vim.deepcopy({ ... }), select("#", ...) == #args })
    end
  end
  return answers
end

describe("the fake ObjectStore, as the real one", function()
  it("offers the same reads, each handed its arguments and answered with what git says", function()
    for which, objects in pairs(stores(echoing())) do
      local reads = objects:reads(need.pr(7))
      local names = require("support.sorted").keys(reads)
      eq(require("support.sorted").keys(ARGS), names, which)
      for name, args in pairs(ARGS) do
        eq(ok({ name, args, true }), answer(function(cb)
          reads[name](unpack(vim.list_extend(vim.list_slice(args), { cb })))
        end, name), which)
      end
    end
  end)

  it("answers a failed read with git's failure", function()
    local answers = echoing()
    local failure = { kind = "local_failed", op = "show", detail = "git exited 128" }
    answers.show = function()
      return err(failure)
    end
    for which, objects in pairs(stores(answers)) do
      eq(err(failure), answer(function(cb)
        objects:reads(need.pr(7)).show(sha(1), "a.lua", cb)
      end, which), which)
    end
  end)

  it("raises on a read without its callback, and on a need core/object_need did not build", function()
    for _, objects in pairs(stores(echoing())) do
      for name, args in pairs(ARGS) do
        raises(function()
          objects:reads(need.pr(7))[name](unpack(args))
        end, ("argument %d must be the callback"):format(#args + 1))
      end
      for _, bad in ipairs({ {}, { kind = "tree" }, "pr" }) do
        for _, method in ipairs({ "reads", "pin" }) do
          raises(function()
            objects[method](objects, bad)
          end, "not an ObjectNeed")
        end
      end
    end
  end)

  it("property: a PR is pinned while a pin of it is not let go, however often a lease is called", function()
    property(function(rand)
      local steps = {}
      for i = 1, rand(1, 12) do
        steps[i] = rand(1, 2) == 1 and { pin = rand(1, 3), oids = rand(1, 2) == 1 } or { release = rand(1, 6) }
      end
      return steps
    end, function(steps)
      local seen = {}
      for which, objects in pairs(stores(echoing())) do
        local leases, states = {}, {}
        for i, step in ipairs(steps) do
          if step.pin then
            leases[#leases + 1] = objects:pin(step.oids and need.pr_oids(step.pin, { sha(9) }).value or need.pr(step.pin))
          elseif leases[step.release] then
            leases[step.release]()
          end
          states[i] = { objects:pinned(1), objects:pinned(2), objects:pinned(3) }
        end
        seen[which] = states
      end
      eq(seen.real, seen.fake)
    end)
  end)

  it("a pin of objects alone pins no PR", function()
    for which, objects in pairs(stores(echoing())) do
      objects:pin(need.oids({ sha(1) }).value)
      eq(false, objects:pinned(1), which)
    end
  end)
end)
