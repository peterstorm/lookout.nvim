-- tests/support/driver.lua: the production-path triggers and the bounded waits every driving spec shares.
local driver = require("support.driver")
local world = require("support.world")

---The error `fn` raises (it must raise), as a string.
local function raised(fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error")
  return tostring(e)
end

local function scratch()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  return buf
end

describe("support.driver triggers", function()
  it("WAIT_MS is the declared budget (support.budget)", function()
    eq(require("support.budget").WAIT_MS, driver.WAIT_MS)
    eq(world.WAIT_MS, driver.WAIT_MS)
  end)

  it("press types keys through the input queue, termcodes translated, and runs them before returning", function()
    local buf = scratch()
    driver.press("ihello<CR>world<Esc>")
    eq({ "hello", "world" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    eq("n", vim.api.nvim_get_mode().mode)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("press applies the buffer's maps, as a user's keys do", function()
    local buf = scratch()
    local hit = 0
    vim.keymap.set("n", "<C-s>", function()
      hit = hit + 1
    end, { buffer = buf })
    driver.press("<C-s>")
    eq(1, hit)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("review runs :Review with each argument as typed", function()
    local buf = scratch()
    local got
    vim.api.nvim_buf_create_user_command(buf, "Review", function(c)
      got = c.fargs
    end, { nargs = "*" })
    driver.review("142", "split")
    eq({ "142", "split" }, got)
    driver.review()
    eq({}, got)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("fire runs the event's autocommands, for the buffer when one is named", function()
    local group = vim.api.nvim_create_augroup("support_driver_spec", { clear = true })
    local a, b = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)
    local seen = {}
    for _, buf in ipairs({ a, b }) do
      vim.api.nvim_create_autocmd("BufEnter", {
        group = group,
        buffer = buf,
        callback = function(ev)
          seen[#seen + 1] = ev.buf
        end,
      })
    end
    vim.api.nvim_create_autocmd("FocusGained", {
      group = group,
      callback = function()
        seen[#seen + 1] = "focus"
      end,
    })
    driver.fire("BufEnter", b)
    driver.fire("FocusGained")
    eq({ b, "focus" }, seen)
    vim.api.nvim_del_augroup_by_id(group)
    vim.api.nvim_buf_delete(a, { force = true })
    vim.api.nvim_buf_delete(b, { force = true })
  end)

  it("settle runs the event loop for its time (200 ms by default), landing queued work", function()
    local ran = false
    vim.schedule(function()
      ran = true
    end)
    local t0 = vim.uv.hrtime()
    driver.settle(60)
    truthy(ran, "a scheduled callback ran")
    truthy((vim.uv.hrtime() - t0) / 1e6 >= 55, "waited its time")
    t0 = vim.uv.hrtime()
    driver.settle()
    truthy((vim.uv.hrtime() - t0) / 1e6 >= 190, "200 ms by default")
  end)

  it("messages answers the text of every captured vim.notify, oldest first, as strings", function()
    vim.notify("first")
    vim.notify("second", vim.log.levels.WARN)
    eq({ "first", "second" }, driver.messages())
  end)
end)

describe("support.driver waits", function()
  it("wait_for answers the predicate's value once it is neither nil nor false", function()
    local n = 0
    local got = driver.wait_for("a count of 3", function()
      n = n + 1
      return n >= 3 and { n = n } or (n == 1 and false or nil)
    end)
    eq({ n = 3 }, got)
  end)

  it("wait_for waits for work landing later (a deferred callback)", function()
    local done
    vim.defer_fn(function()
      done = "landed"
    end, 30)
    eq("landed", driver.wait_for("the deferred callback", function()
      return done
    end))
  end)

  it("wait_for times out after `ms` naming what it waited for, at the caller's line", function()
    local t0 = vim.uv.hrtime()
    local e = raised(function()
      driver.wait_for("nothing", function()
        return false
      end, 50)
    end)
    local took = (vim.uv.hrtime() - t0) / 1e6
    truthy(took >= 45 and took < 45 + driver.WAIT_MS, ("waited %d ms"):format(took))
    truthy(e:find("timed out waiting for nothing after 50 ms", 1, true), e)
    truthy(e:find("driver_spec.lua:%d+:"), "located at the spec line: " .. e)
    truthy(not e:find("; now:", 1, true), "no detail without a detail function: " .. e)
  end)

  it("wait_for adds the detail to a timeout: a string as is, anything else inspected", function()
    local e = raised(function()
      driver.wait_for("x", function() end, 20, function()
        return "line one\nline two"
      end)
    end)
    truthy(e:find("timed out waiting for x after 20 ms; now: line one\nline two", 1, true), e)
    e = raised(function()
      driver.wait_for("y", function() end, 20, function()
        return { "a", 1 }
      end)
    end)
    truthy(e:find('; now: { "a", 1 }', 1, true), e)
  end)

  it("wait_for calls the detail only on a timeout", function()
    driver.wait_for("at once", function()
      return true
    end, nil, function()
      error("the detail ran")
    end)
  end)

  it("wait_for defaults to WAIT_MS", function()
    local t0 = vim.uv.hrtime()
    raised(function()
      driver.wait_for("never", function()
        return nil
      end)
    end)
    truthy((vim.uv.hrtime() - t0) / 1e6 >= driver.WAIT_MS - 5, "waited WAIT_MS")
  end)

  it("wait_eq passes once the value deep-equals what it wants", function()
    local v = { 1 }
    vim.defer_fn(function()
      v = { 1, 2 }
    end, 20)
    driver.wait_eq("the list", { 1, 2 }, function()
      return v
    end)
  end)

  it("wait_eq fails as eq does, with both values, at the caller's line", function()
    local e = raised(function()
      driver.wait_eq("the list", { 1, 2 }, function()
        return { 1 }
      end, 20)
    end)
    truthy(e:find("the list: expected { 1, 2 }\n     got { 1 }", 1, true), e)
    truthy(e:find("driver_spec.lua:%d+:"), e)
  end)
end)
