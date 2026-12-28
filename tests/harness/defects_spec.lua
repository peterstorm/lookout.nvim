-- tests/support/defects.lua: what a spec sees of a defect in a flow.
local defects = require("support.defects")
local results = require("support.results")
local raised = require("core.support.contract").raised

describe("support.defects", function()
  it("answers every error raised on a later tick, in order, also one a scheduled function schedules, and restores vim.schedule", function()
    local before, ran = vim.schedule, false
    local surfaced = defects.surfaced_by(function()
      vim.schedule(function()
        error("first", 0)
      end)
      vim.schedule(function()
        ran = true
      end)
      vim.schedule(function()
        vim.schedule(function()
          error("second", 0)
        end)
      end)
    end)
    eq({ { "first", "second" }, true, true }, { surfaced, ran, vim.schedule == before })
  end)

  it("sees a defect lookout.async surfaces, with its traceback", function()
    local surfaced = defects.surfaced_by(function()
      require("lookout.async").surface("boom\nstack traceback:\n\there")
    end)
    defects.surfaced_once(surfaced, "boom")
  end)

  it("raises what the body itself raises, and restores vim.schedule", function()
    local before = vim.schedule
    truthy(raised(function()
      defects.surfaced_by(function()
        error("the body")
      end)
    end):find("the body", 1, true))
    eq(true, vim.schedule == before)
  end)

  it("surfaced_once fails on none, on two, on another defect, and on one without a traceback, naming the case", function()
    local whole = "boom\nstack traceback:"
    for _, surfaced in ipairs({ {}, { whole, whole }, { "other\nstack traceback:" }, { "boom" } }) do
      truthy(raised(function()
        defects.surfaced_once(surfaced, "boom", "the case")
      end):find("the case: ", 1, true), vim.inspect(surfaced))
    end
    defects.surfaced_once({ whole }, "boom")
  end)

  it("answered_defect fails unless it is one local_failed of that op, naming the defect on one line", function()
    local function failed(op, detail)
      return results.err({ kind = "local_failed", op = op, detail = detail })
    end
    defects.answered_defect({ failed("x.read", "f.lua:1: boom") }, "x.read", "boom")
    for _, got in ipairs({
      {},
      { failed("x.read", "boom"), failed("x.read", "boom") },
      { results.ok(1) },
      { results.err({ kind = "fetch_failed", op = "x.read", detail = "boom" }) },
      { failed("x.write", "boom") },
      { failed("x.read", "other") },
      { failed("x.read", "boom\nstack traceback:") },
    }) do
      truthy(raised(function()
        defects.answered_defect(got, "x.read", "boom")
      end):find("x.read", 1, true), vim.inspect(got))
    end
  end)
end)
