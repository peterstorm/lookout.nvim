-- tests/wiring/support/cases.lua: the case wrapper every review-tab wiring spec ends its cases with. It
-- must run the close however the case ended, and it must report the case's own error before a failed
-- close's, so the first line of a failure names what the case decided. The slow_git patch must end every
-- delay however its body ends.

local cases = require("wiring.support.cases")
local patch = require("support.patch")

---What `fn` raised, as a string, or nil.
local function raised(fn)
  local ok, err = pcall(fn)
  return not ok and tostring(err) or nil
end

local function fails(msg)
  return function()
    error(msg, 0)
  end
end

describe("wiring cases: closing", function()
  it("runs the close after a body that passed, and raises nothing when the close passes too", function()
    local order = {}
    cases.closing(function()
      order[#order + 1] = "body"
    end, function()
      order[#order + 1] = "close"
    end)
    eq({ "body", "close" }, order)
  end)

  it("runs the close after a body that raised, and raises the body's error first, then the close's", function()
    local closed = false
    local err = raised(function()
      cases.closing(fails("the case's own failure"), function()
        closed = true
        error("the close failed", 0)
      end)
    end)
    eq(true, closed, "the close ran")
    local body_at = assert(err):find("the case's own failure", 1, true)
    local close_at = err:find("\nthe close failed", 1, true)
    truthy(body_at and close_at and body_at < close_at, err)
  end)

  it("raises the body's error with its traceback when only the body failed", function()
    local err = raised(function()
      cases.closing(fails("only the case"), function() end)
    end)
    truthy(err and vim.startswith(err, "only the case") and err:find("stack traceback", 1, true), tostring(err))
  end)

  it("raises the close's error alone when only the close failed", function()
    eq("only the close", raised(function()
      cases.closing(function() end, fails("only the close"))
    end))
  end)
end)

describe("wiring cases: slow_git", function()
  it("sets the delays for the body and ends them even when the body raises", function()
    local before = vim.env.LOOKOUT_SLOW_GIT
    local seen
    local err = raised(function()
      patch.with_patched(cases.slow_git({ diff = 20, ["merge-base"] = 10 }), function()
        seen = vim.env.LOOKOUT_SLOW_GIT
        error("the body failed", 0)
      end)
    end)
    eq("the body failed", err)
    eq("diff:20,merge-base:10", seen)
    eq(nil, vim.env.LOOKOUT_SLOW_GIT, "no delay left behind")
    vim.env.LOOKOUT_SLOW_GIT = before
  end)
end)
