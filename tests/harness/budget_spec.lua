-- support/budget: NFR-001's limits scale with the declared wait budget, and always stay below the slow
-- process's answer time, so a non-blocking case still fails a dispatch that waits for that process.

local function fresh(wait_ms)
  local saved = vim.env.LOOKOUT_WAIT_MS
  vim.env.LOOKOUT_WAIT_MS = wait_ms
  package.loaded["support.budget"] = nil
  local ok, budget = pcall(require, "support.budget")
  vim.env.LOOKOUT_WAIT_MS = saved
  package.loaded["support.budget"] = nil
  assert(ok, budget)
  return budget
end

describe("support.budget", function()
  it("keeps NFR-001's own limits, 50 and 100 ms, on the default budget", function()
    local b = fresh(nil)
    eq(1500, b.WAIT_MS)
    eq({ return_ms = 50, gap_ms = 100 }, b.nfr001(1000))
  end)

  it("never goes below NFR-001's limits on a budget shorter than the default", function()
    eq({ return_ms = 50, gap_ms = 100 }, fresh("500").nfr001(1000))
  end)

  it("scales with a longer budget: CI's 5000 ms gives 166 and 333 ms", function()
    local b = fresh("5000")
    eq(5000, b.WAIT_MS)
    eq({ return_ms = 166, gap_ms = 333 }, b.nfr001(1000))
  end)

  it("stays below a quarter and a half of the slow process's answer time, however long the budget", function()
    for _, wait in ipairs({ "1500", "5000", "60000" }) do
      for _, delay in ipairs({ 300, 1000, 1500 }) do
        local l = fresh(wait).nfr001(delay)
        truthy(l.return_ms <= delay / 4 and l.gap_ms <= delay / 2, ("WAIT_MS %s, delay %d: %s"):format(wait, delay, vim.inspect(l)))
      end
    end
  end)

  it("timeout_ms keeps the limit on the default budget, scales it with a longer one and stays below the slow answer", function()
    eq(200, fresh(nil).timeout_ms(200, 1000))
    eq(200, fresh("500").timeout_ms(200, 1000))
    eq(666, fresh("5000").timeout_ms(200, 1000))
    for _, wait in ipairs({ "1500", "5000", "60000" }) do
      truthy(fresh(wait).timeout_ms(200, 1000) <= 750, "the slow process is still stopped: WAIT_MS " .. wait)
    end
  end)

  it("answer_bound adds the slack on the default budget, scales it with a longer one and stays at the slow answer", function()
    eq(900, fresh(nil).answer_bound(300, 600, 1500))
    eq(900, fresh("500").answer_bound(300, 600, 1500))
    eq(1300, fresh("3000").answer_bound(300, 500, 5000))
    for _, wait in ipairs({ "1500", "5000", "60000" }) do
      truthy(fresh(wait).answer_bound(300, 600, 1500) <= 1500, "capped at the slow answer: WAIT_MS " .. wait)
    end
  end)
end)
