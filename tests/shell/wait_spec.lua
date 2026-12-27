-- shell/wait: a bounded wait says how it ended, and one the user broke off with Ctrl-C is no timeout.

local function wait(...)
  return require("lookout.shell.wait")(...)
end

local function never()
  return false
end

---Types Ctrl-C `ms` from now, as a user would while Neovim waits.
---@param ms integer
local function interrupt_in(ms)
  local timer = assert(vim.uv.new_timer())
  timer:start(ms, 0, function()
    timer:close()
    vim.api.nvim_input("<C-c>")
  end)
end

describe("shell/wait", function()
  it("answers done once the condition holds, running the event loop meanwhile", function()
    local reached = false
    vim.defer_fn(function()
      reached = true
    end, 20)
    eq("done", wait(5000, function()
      return reached
    end))
    eq("done", wait(5000, function()
      return true
    end), "a condition that holds already")
  end)

  it("answers timed_out once the time passed, and interrupted when the user pressed Ctrl-C", function()
    eq("timed_out", wait(30, never))
    interrupt_in(30)
    eq("interrupted", wait(5000, never))
    eq("timed_out", wait(30, never), "the interrupt is spent")
  end)
end)
