-- tests/support/cleanup.lua: what a testcase changed outside itself, put back when it ends. Each case leaves its
-- cleanups to the runner and the next one looks.
local cleanup = require("support.cleanup")

local VAR = "LOOKOUT_CLEANUP_SPEC"
local ran = {}

---Runs `body` as the runner runs a testcase's end: with after_each_check collecting; answers the checks still
---registered after each ran once, and what they raised.
local function ending(body)
  local checks, raised = {}, {}
  local real = _G.after_each_check
  _G.after_each_check = function(fn)
    checks[#checks + 1] = fn
    return function()
      for i, c in ipairs(checks) do
        if c == fn then
          table.remove(checks, i)
        end
      end
    end
  end
  local ok, e = pcall(body)
  _G.after_each_check = real
  assert(ok, e)
  for _, check in ipairs(vim.list_slice(checks)) do
    local fine, why = pcall(check)
    if not fine then
      raised[#raised + 1] = why
    end
  end
  return checks, raised
end

describe("support.cleanup", function()
  it("restores the variable set twice, last change first", function()
    vim.env[VAR] = "before"
    local left = ending(function()
      cleanup.set_env(VAR, "one")
      cleanup.set_env(VAR, nil)
      eq(nil, vim.env[VAR])
    end)
    eq({ "before", 0 }, { vim.env[VAR], #left })
    vim.env[VAR] = nil
  end)

  it("runs every cleanup, a failing one included, then raises every failure", function()
    local _, raised = ending(function()
      for _, name in ipairs({ "first", "second", "third" }) do
        cleanup.after_this_testcase(function()
          ran[#ran + 1] = name
          if name ~= "first" then
            error("bad " .. name, 0)
          end
        end)
      end
    end)
    eq({ "third", "second", "first" }, ran)
    eq({ "2 testcase cleanup(s) failed:\nbad third\nbad second" }, raised)
  end)

  it("leaves a cleanup to the end of its own testcase", function()
    cleanup.after_this_testcase(function()
      ran = { "ended" }
    end)
    eq({ "third", "second", "first" }, ran)
  end)

  it("has run it before the next", function()
    eq({ "ended" }, ran)
  end)
end)
