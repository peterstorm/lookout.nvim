-- support/loop_monitor: a blocked loop is told from a stopped machine. The machine is stopped for real, by SIGSTOP on
-- a second Neovim (stopping this one would hand a developer's terminal job back to their shell).

local monitor = require("support.loop_monitor")

local BLOCK_MS = 400
local COUNTED_MS = BLOCK_MS / 2 -- of a block, at least: the machine running this may really stall meanwhile

describe("support.loop_monitor: the longest block", function()
  local function span(from, to)
    return { from = from, to = to }
  end

  it("is the longest gap when the witness never stopped", function()
    eq(40, monitor.longest_block({ span(0, 10), span(10, 50), span(50, 61) }, {}))
  end)

  it("takes off a gap the part a stall shares with it, and nothing else", function()
    eq(0, monitor.longest_block({ span(100, 500) }, { span(90, 510) }))
    eq(300, monitor.longest_block({ span(100, 500) }, { span(200, 300) }), "a block a stall fell into still counts")
    eq(400, monitor.longest_block({ span(100, 500) }, { span(500, 900), span(0, 100) }), "a stall beside the gap")
    eq(50, monitor.longest_block({ span(0, 400), span(400, 450) }, { span(0, 400) }), "the next gap is the longest left")
  end)

  it("never exceeds the longest gap, and a gap without a stall in it always counts in full", function()
    property(function(rand)
      local gaps, stalls, at = {}, {}, 0
      for _ = 1, rand(1, 12) do
        local to = at + rand(1, 500)
        gaps[#gaps + 1] = span(at, to)
        at = to
      end
      local from = rand(0, 50)
      while from < at do
        local to = from + rand(1, 300)
        stalls[#stalls + 1] = span(from, to)
        from = to + rand(0, 400)
      end
      return { gaps = gaps, stalls = stalls }
    end, function(case)
      local block = monitor.longest_block(case.gaps, case.stalls)
      truthy(block >= 0, "negative")
      truthy(block <= monitor.longest_block(case.gaps, {}), "longer than the longest gap")
      for _, gap in ipairs(case.gaps) do
        local clear = vim.iter(case.stalls):all(function(stall)
          return stall.to <= gap.from or stall.from >= gap.to
        end)
        truthy(not clear or block >= gap.to - gap.from, "a gap without a stall was shortened")
      end
    end)
  end)
end)

describe("support.loop_monitor on a real loop", function()
  ---Runs the loop for a moment either side of `fn`, monitored.
  local function monitored(fn)
    local m = monitor.start()
    vim.wait(50)
    fn()
    vim.wait(50)
    return m.stop()
  end

  it("counts a loop that slept, and one that computed", function()
    truthy(monitored(function()
      vim.uv.sleep(BLOCK_MS)
    end) >= COUNTED_MS, "asleep")
    truthy(monitored(function()
      local till = vim.uv.hrtime() + BLOCK_MS * 1e6
      while vim.uv.hrtime() < till do
      end
    end) >= COUNTED_MS, "computing")
  end)

  it("ticks while the loop runs, and counts from the start up to the stop", function()
    local gap, ticks = monitored(function() end)
    truthy(ticks >= 1, "ticks")
    truthy(gap > 0, "gap")
    local m = monitor.start()
    vim.uv.sleep(BLOCK_MS)
    local blocked, none = m.stop()
    truthy(blocked >= COUNTED_MS, "blocked from the start to the stop")
    eq(0, none, "the timer never fired")
  end)

  it("does not count the time the whole process was stopped", function()
    local script = vim.fn.tempname() .. ".lua"
    require("support.files").write(script, ([[
      package.path = %q .. "/tests/?.lua;" .. package.path
      local last, longest, done = vim.uv.hrtime(), 0, false
      local plain = vim.uv.new_timer() -- what a monitor without a witness would say
      plain:start(10, 10, function()
        local now = vim.uv.hrtime()
        longest, last = math.max(longest, now - last), now
      end)
      local m = require("support.loop_monitor").start()
      vim.wait(50)
      vim.uv.spawn("sh", { args = { "-c", "kill -STOP $1; sleep 0.6; kill -CONT $1", "sh", tostring(vim.uv.os_getpid()) } }, function()
        done = true
      end)
      assert(vim.wait(20000, function() return done end, 5), "never continued")
      vim.wait(50)
      io.stdout:write(vim.json.encode({ blocked = (m.stop()), plain = longest / 1e6 }))
    ]]):format(require("harness.child").ROOT))
    local r = require("support.system").run({ vim.v.progpath, "--headless", "-l", script }, {}):wait(30000)
    eq(0, r.code, r.stderr)
    local seen = vim.json.decode(r.stdout)
    truthy(seen.plain >= 500, ("premise: the process was stopped (%.0f ms)"):format(seen.plain))
    truthy(seen.plain - seen.blocked >= 500, ("counted %.0f of the %.0f ms"):format(seen.blocked, seen.plain))
  end)
end)
