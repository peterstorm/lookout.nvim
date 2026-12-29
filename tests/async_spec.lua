-- async (AD-2, AD-5): sequential flows over callback ports. A view flow ends silently at the first await
-- whose answer arrives after its lookout.Token went stale, and needs an error handler; an effect flow runs to its
-- end and answers its caller with the Result it returns. Ports answer a callback exactly once with a lookout.Result; `await` suspends the flow until
-- then. Generations makes the tokens.

local function ok(v)
  return { ok = true, value = v }
end

---A port that answers only when the test says so: `start` is what a flow awaits, `answer(r)` replies.
local function deferred()
  local port = { cb = nil }
  function port.start(cb)
    port.cb = cb
  end
  function port.answer(r)
    assert(port.cb, "the flow has not awaited this port yet")
    port.cb(r)
  end
  return port
end

local raises = require("core.support.contract").raises

---A handler for flows that must not fail: a defect fails the testcase.
local function unexpected(msg)
  error("unexpected defect in a flow: " .. msg, 0)
end

---A handler that records what it is given.
local function recorder()
  local msgs = {}
  return msgs, function(msg)
    msgs[#msgs + 1] = msg
  end
end

---A token the test turns stale by hand, counting its calls.
local function switch()
  local s = { live = true, calls = 0 }
  function s.token()
    s.calls = s.calls + 1
    return s.live
  end
  return s
end

---Runs `fn(queue)` with vim.schedule queueing its callbacks, so a test decides when the next tick comes.
local function with_ticks(fn)
  local original, queue = vim.schedule, {}
  vim.schedule = function(cb)
    queue[#queue + 1] = cb
  end
  local good, e = pcall(fn, queue)
  vim.schedule = original
  if not good then
    error(e, 0)
  end
end

---Callable, but not a function, as the LogPort is: async takes functions only.
local CALLABLE = setmetatable({}, {
  __call = function()
    error("async called a table")
  end,
})

local surfacing_again ---@type fun()?  puts async.surface back after a testcase that stood in for it
after_each_check(function()
  if surfacing_again then
    surfacing_again()
    surfacing_again = nil
  end
end)

---Runs `fn` as an effect flow whose answer no one reads. `on_error` is given what the flow surfaces, in its caller
---instead of on the next tick, until the testcase ends.
local function effect(fn, on_error)
  local async = require("lookout.async")
  if not surfacing_again then
    local surface = async.surface
    surfacing_again = function()
      async.surface = surface
    end
  end
  async.surface = on_error
  async.effect("test", function()
    fn()
    return ok(nil)
  end, function() end, { log = function() end })
end

---A view flow whose defects `on_error` takes.
local function view(token, fn, on_error)
  require("lookout.async").view(token, fn, { caught = on_error })
end

---Each way to start a flow that never goes stale here: what both kinds share is tested through both.
local KINDS = {
  view = function(fn, on_error)
    view(function()
      return true
    end, fn, on_error)
  end,
  effect = effect,
}

describe("async", function()
  it("AS-029: FR-030: exports two ways to start a flow, view and effect, and no run", function()
    local exports = vim.tbl_keys(require("lookout.async"))
    table.sort(exports)
    eq({ "Generations", "all", "await", "effect", "lane", "on_stale", "report", "reporting", "surface", "surfacing", "view" }, exports)
  end)
end)

for kind, start in vim.spairs(KINDS) do
  describe("async." .. kind .. ", as any flow", function()
    it("runs at once up to its first await", function()
      local async = require("lookout.async")
      local trail = {}
      start(function()
        trail[#trail + 1] = "start"
        async.await(deferred().start)
        trail[#trail + 1] = "after"
      end, unexpected)
      eq({ "start" }, trail)
    end)

    it("AS-024: resumes once per answer, in the order written, and runs to its end", function()
      local async = require("lookout.async")
      local a, b, c, trail = deferred(), deferred(), deferred(), {}
      start(function()
        trail[#trail + 1] = async.await(a.start).value
        for _, r in ipairs(async.all({ b.start, c.start })) do
          trail[#trail + 1] = r.value
        end
        trail[#trail + 1] = "end"
      end, unexpected)
      eq({}, trail)
      a.answer(ok("a"))
      eq({ "a" }, trail)
      c.answer(ok("c"))
      eq({ "a" }, trail, "the flow waits for every answer of the all")
      b.answer(ok("b"))
      eq({ "a", "b", "c", "end" }, trail)
    end)

    it("AS-028: hands a defect to the handler with the flow's traceback, before and after an await", function()
      local async = require("lookout.async")
      local msgs, on_error = recorder()
      local port = deferred()
      start(function()
        error("boom before")
      end, on_error)
      start(function()
        async.await(port.start)
        error("boom after")
      end, on_error)
      eq(1, #msgs)
      port.answer(ok(1)) -- the port sees no raise
      eq(2, #msgs)
      for i, needle in ipairs({ "boom before", "boom after" }) do
        truthy(msgs[i]:find(needle, 1, true) and msgs[i]:find("stack traceback", 1, true), msgs[i])
      end
    end)

    it("AS-028: a port raising in its own call is the flow's defect", function()
      local async = require("lookout.async")
      local msgs, on_error = recorder()
      start(function()
        async.await(function()
          error("port broke")
        end)
      end, on_error)
      eq(1, #msgs)
      truthy(msgs[1]:find("port broke", 1, true), msgs[1])
    end)

    it("await raises at the call for a port that is not a function, a callable table included", function()
      local async = require("lookout.async")
      local here = debug.getinfo(1, "S").short_src .. ":"
      for _, case in ipairs({ { "nil", nil }, { "string", "port" }, { "table", CALLABLE } }) do
        local msgs, on_error = recorder()
        local resumed = false
        start(function()
          async.await(case[2])
          resumed = true
        end, on_error)
        eq({ 1, false }, { #msgs, resumed }, case[1])
        truthy(msgs[1]:find("async.await expects a function as its port, got " .. case[1], 1, true), msgs[1])
        eq(1, msgs[1]:find(here, 1, true), "raised at the call site, got " .. msgs[1])
      end
    end)

    it("await and all raise at the call for a dispose that is not a function, and start no port", function()
      local async = require("lookout.async")
      local here = debug.getinfo(1, "S").short_src .. ":"
      local port = deferred()
      for _, case in ipairs({ { "string", "dispose" }, { "table", CALLABLE } }) do
        for name, wait in pairs({
          await = function()
            async.await(port.start, case[2])
          end,
          all = function()
            async.all({ port.start }, case[2])
          end,
        }) do
          local msgs, on_error = recorder()
          start(wait, on_error)
          eq({ 1, false }, { #msgs, port.cb ~= nil }, name .. " " .. case[1])
          truthy(msgs[1]:find(("async.%s expects a function as its dispose, got %s"):format(name, case[1]), 1, true), msgs[1])
          eq(1, msgs[1]:find(here, 1, true), "raised at the call site, got " .. msgs[1])
        end
      end
    end)

    it("all raises at the call for a port that is not a function, and starts none", function()
      local async = require("lookout.async")
      local here = debug.getinfo(1, "S").short_src .. ":"
      local a, b = deferred(), deferred()
      for _, case in ipairs({
        { "a table as its list of ports, got nil", nil },
        { "a table as its list of ports, got function", a.start },
        { "a function as its port 1, got nil", { nil, b.start } },
        { "a function as its port 2, got nil", { a.start, nil, b.start } },
        { "a function as its port 2, got string", { a.start, "port" } },
        { "a function as its port 2, got table", { a.start, CALLABLE } },
        { "a function as its port 1, got nil", { named = a.start } },
      }) do
        local msgs, on_error = recorder()
        local resumed = false
        start(function()
          async.all(case[2])
          resumed = true
        end, on_error)
        eq({ 1, false }, { #msgs, resumed }, case[1])
        truthy(msgs[1]:find("async.all expects " .. case[1], 1, true), msgs[1])
        eq(1, msgs[1]:find(here, 1, true), "raised at the call site, got " .. msgs[1])
      end
      eq({}, { a.cb, b.cb }, "no port was started")
    end)

    it("a flow that yields by itself has a defect: the handler gets it, and nothing yielded is called", function()
      local called = false
      local function yielded()
        called = true
      end
      for _, value in ipairs({ "a string", yielded, {}, false }) do
        local msgs, on_error = recorder()
        local resumed = false
        start(function()
          coroutine.yield(value)
          resumed = true
        end, on_error)
        eq({ 1, false, false }, { #msgs, resumed, called }, "yielding a " .. type(value))
        truthy(msgs[1]:find("yielded", 1, true) and msgs[1]:find("stack traceback", 1, true), msgs[1])
      end
      local msgs, on_error = recorder()
      start(function()
        coroutine.yield()
      end, on_error)
      eq(1, #msgs, "yielding nothing")
    end)

    it("a flow that yields by itself after an await reaches its handler, not the port", function()
      local async = require("lookout.async")
      local msgs, on_error = recorder()
      local port = deferred()
      start(function()
        async.await(port.start)
        coroutine.yield("a string")
      end, on_error)
      port.answer(ok(1))
      eq(1, #msgs)
    end)

    it("a second answer raises in the port and never resumes the flow again", function()
      local async = require("lookout.async")
      local port, resumed = deferred(), 0
      start(function()
        async.await(port.start)
        resumed = resumed + 1
        async.await(deferred().start)
        resumed = resumed + 1
      end, unexpected)
      port.answer(ok(1))
      raises(function()
        port.answer(ok(2))
      end, "answered twice")
      eq(1, resumed)
    end)

    it("survives garbage collection while its port holds the callback", function()
      local async = require("lookout.async")
      local port, got = deferred(), nil
      start(function()
        got = async.await(port.start)
      end, unexpected)
      collectgarbage("collect")
      collectgarbage("collect")
      port.answer(ok("kept"))
      eq(ok("kept"), got)
    end)
  end)
end

describe("async.view", function()
  it("raises at the start when its token is not a function", function()
    local async = require("lookout.async")
    raises(function()
      async.view(nil, function() end, { log = unexpected })
    end, "async.view expects a function as its token")
  end)

  it("AS-027: raises at the start without a flow, or without a log or a taker of its defects, and runs nothing", function()
    local async = require("lookout.async")
    local ran = false
    local function live()
      return true
    end
    for _, case in ipairs({
      { "a table as its options, got nil", nil },
      { "a table as its options, got function", async.surface },
      { "a function as its log, got nil", {} },
      { "a function as its log, got table", { log = CALLABLE } },
      { "a function as its on_defect, got string", { log = unexpected, on_defect = "ended" } },
      { "a function as its taker of its defects, got string", { caught = "handler" } },
    }) do
      raises(function()
        async.view(live, function()
          ran = true
        end, case[2])
      end, "async.view expects " .. case[1])
    end
    raises(function()
      async.view(live, "not a function", { log = unexpected })
    end, "async.view expects a function as its flow")
    eq(false, ran)
  end)

  ---Runs `fn` as a live view flow that logs: what happened, in order, and each message by where it went.
  local function logged_view(fn, on_defect)
    local async = require("lookout.async")
    local seen = { trail = {}, log = {} }
    seen.surface = require("support.defects").surfaced_by(function()
      async.view(function()
        return true
      end, fn, {
        log = function(line)
          seen.trail[#seen.trail + 1] = "logged"
          seen.log[#seen.log + 1] = line
        end,
        on_defect = on_defect and function()
          seen.trail[#seen.trail + 1] = "on_defect"
          on_defect()
        end,
      })
    end)
    return seen
  end

  it("a defect is logged with its traceback, `on_defect` runs, and it surfaces once", function()
    for _, on_defect in ipairs({ function() end, false }) do
      local seen = logged_view(function()
        error("the flow broke")
      end, on_defect or nil)
      eq(on_defect and { "logged", "on_defect" } or { "logged" }, seen.trail)
      eq(1, #seen.surface)
      eq(seen.surface, seen.log)
      truthy(seen.log[1]:find("the flow broke", 1, true) and seen.log[1]:find("stack traceback", 1, true), seen.log[1])
    end
  end)

  it("a flow without a defect logs nothing and does not call `on_defect`", function()
    eq({ trail = {}, log = {}, surface = {} }, logged_view(function() end, unexpected))
  end)

  it("an `on_defect` that raises is logged and surfaces too, and hides nothing", function()
    local seen = logged_view(function()
      error("the flow broke")
    end, function()
      error("letting go broke")
    end)
    eq(2, #seen.log)
    truthy(seen.log[1]:find("the flow broke", 1, true) and seen.log[2]:find("letting go broke", 1, true), vim.inspect(seen.log))
    table.sort(seen.log)
    table.sort(seen.surface)
    eq(seen.log, seen.surface)
  end)

  it("runs nothing when its token is already stale", function()
    local async = require("lookout.async")
    local ran = false
    view(function()
      return false
    end, function()
      ran = true
    end, unexpected)
    eq(false, ran)
  end)

  it("AS-023: ends silently at the await whose answer arrives after the token went stale", function()
    local async = require("lookout.async")
    local s, a, b, trail = switch(), deferred(), deferred(), {}
    view(s.token, function()
      trail[#trail + 1] = "start"
      async.await(a.start)
      trail[#trail + 1] = "a"
      async.await(b.start)
      trail[#trail + 1] = "b"
    end, unexpected)
    a.answer(ok(1))
    s.live = false
    b.answer(ok(2))
    eq({ "start", "a" }, trail)
  end)

  it("AS-023: ends at a synchronous answer too, and no pcall in the flow outlives the end", function()
    local async = require("lookout.async")
    local s, resumed = switch(), false
    view(s.token, function()
      pcall(function()
        async.await(function(cb)
          s.live = false
          cb(ok(1))
        end)
      end)
      resumed = true
    end, unexpected)
    eq(false, resumed)
  end)

  it("AS-023: ends when the port answers synchronously and its call then makes the token stale", function()
    local async = require("lookout.async")
    for _, wait in ipairs({
      function(start)
        async.await(start)
      end,
      function(start)
        async.all({ start })
      end,
    }) do
      local s, resumed = switch(), false
      view(s.token, function()
        wait(function(cb)
          cb(ok(1))
          s.live = false
        end)
        resumed = true
      end, unexpected)
      eq(false, resumed)
    end
  end)

  it("AS-023: a stale answer of an all ends the flow, once every port has answered", function()
    local async = require("lookout.async")
    local s, a, b, resumed, disposed = switch(), deferred(), deferred(), false, {}
    view(s.token, function()
      async.all({ a.start, b.start }, function(answers)
        disposed[#disposed + 1] = answers
      end)
      resumed = true
    end, unexpected)
    b.answer(ok("b"))
    s.live = false
    eq({}, disposed)
    a.answer(ok("a"))
    eq({ { ok("a"), ok("b") } }, disposed, "dispose gets every answer, the ones that arrived in time included")
    eq(false, resumed)
  end)

  it("AS-023: an all whose synchronous answer is stale ends only once its deferred port has answered", function()
    local async = require("lookout.async")
    local s, late, resumed, disposed = switch(), deferred(), false, {}
    view(s.token, function()
      async.all({
        late.start,
        function(cb)
          s.live = false
          cb(ok("now"))
        end,
      }, function(answers)
        disposed[#disposed + 1] = answers
      end)
      resumed = true
    end, unexpected)
    eq({}, disposed, "the deferred port has not answered yet")
    late.answer(ok("late"))
    eq({ { ok("late"), ok("now") } }, disposed)
    eq(false, resumed)
  end)

  it("asks its token once at the start, then once per awaited answer, for await and for each answer of an all", function()
    local async = require("lookout.async")
    local s, a, b, c = switch(), deferred(), deferred(), deferred()
    local function now(cb)
      cb(ok("now"))
    end
    local seen = {}
    view(s.token, function()
      seen.start = s.calls
      async.await(a.start)
      seen.await = s.calls
      async.await(now)
      seen.sync = s.calls
      async.all({ b.start, now, c.start })
      seen.all = s.calls
      async.all({})
      seen.none = s.calls
    end, unexpected)
    a.answer(ok(1))
    eq(4, s.calls, "the all's synchronous answer was checked")
    c.answer(ok(1))
    eq(5, s.calls)
    b.answer(ok(1))
    eq({ start = 1, await = 2, sync = 3, all = 6, none = 6 }, seen)
  end)

  it("a second answer after the stale end still raises in the port", function()
    local async = require("lookout.async")
    local s, port, disposed = switch(), deferred(), 0
    view(s.token, function()
      async.await(port.start, function()
        disposed = disposed + 1
      end)
    end, unexpected)
    s.live = false
    port.answer(ok(1))
    raises(function()
      port.answer(ok(2))
    end, "answered twice")
    eq(1, disposed)
  end)

  it("resumes a flow only while its token is current, for any interleaving (property)", function()
    local async = require("lookout.async")
    property(function(rand)
      local case = { flows = {}, events = {} }
      for f = 1, rand(1, 4) do
        local widths = {}
        for i = 1, rand(1, 4) do
          widths[i] = rand(1, 3) -- the ports awaited together at this step
        end
        case.flows[f] = { key = rand(1, 3), widths = widths }
      end
      for i = 1, rand(1, 40) do
        case.events[i] = rand(1, 8) == 1 and { drop = rand(1, 3) } or { flow = rand(1, #case.flows), pick = rand(1, 3) }
      end
      return case
    end, function(case)
      local gens, owner, real, model = async.Generations.new(), {}, {}, {}
      for f, spec in ipairs(case.flows) do
        local r = { trail = {}, open = {} }
        real[f], model[f] = r, { step = 1, left = spec.widths[1], stale = false, trail = {} }
        owner[spec.key] = f -- a later flow's bump makes the key's earlier flow stale
        view(gens:bump(spec.key), function()
          async.on_stale(function()
            r.trail[#r.trail + 1] = "cleanup"
          end)
          for i, width in ipairs(spec.widths) do
            local starts = {}
            for p = 1, width do
              local port = deferred()
              r.open[p], starts[p] = port, port.start
            end
            async.all(starts, function(answers)
              r.trail[#r.trail + 1] = "dispose " .. i .. " of " .. #answers
            end)
            r.trail[#r.trail + 1] = "resume " .. i
          end
        end, unexpected)
      end
      for _, e in ipairs(case.events) do
        if e.drop then
          gens:drop(e.drop)
          owner[e.drop] = nil
        elseif #real[e.flow].open > 0 then
          local r, m, spec = real[e.flow], model[e.flow], case.flows[e.flow]
          table.remove(r.open, (e.pick - 1) % #r.open + 1).answer(ok(1))
          m.stale = m.stale or owner[spec.key] ~= e.flow
          m.left = m.left - 1
          if m.left == 0 and m.stale then
            vim.list_extend(m.trail, { "dispose " .. m.step .. " of " .. spec.widths[m.step], "cleanup" })
          elseif m.left == 0 then
            m.trail[#m.trail + 1] = "resume " .. m.step
            m.step = m.step + 1
            m.left = spec.widths[m.step]
          end
        end
        for f in ipairs(case.flows) do
          eq(model[f].trail, real[f].trail)
        end
      end
    end)
  end)
end)

describe("async: cleanup of a stale view flow", function()
  it("runs the await's dispose with the answer, then the registered cleanups, latest first", function()
    local async = require("lookout.async")
    for _, sync in ipairs({ false, true }) do
      local s, port, trail = switch(), deferred(), {}
      local function note(what)
        return function(answer)
          trail[#trail + 1] = answer and { what, answer } or what
        end
      end
      view(s.token, function()
        async.on_stale(note("first"))
        async.on_stale(note("second"))
        async.await(function(cb)
          if sync then
            s.live = false
            cb(ok("pin"))
          else
            port.start(cb)
          end
        end, note("dispose"))
      end, unexpected)
      if not sync then
        s.live = false
        port.answer(ok("pin"))
      end
      eq({ { "dispose", ok("pin") }, "second", "first" }, trail)
    end
  end)

  it("runs only the dispose of the await the flow ended at", function()
    local async = require("lookout.async")
    local s, a, b, disposed = switch(), deferred(), deferred(), {}
    view(s.token, function()
      async.await(a.start, function()
        disposed[#disposed + 1] = "a"
      end)
      async.await(b.start, function()
        disposed[#disposed + 1] = "b"
      end)
    end, unexpected)
    a.answer(ok(1))
    s.live = false
    b.answer(ok(1))
    eq({ "b" }, disposed)
  end)

  it("runs none when the flow reaches its end", function()
    local async = require("lookout.async")
    local s, port, ran = switch(), deferred(), false
    local function cleanup()
      ran = true
    end
    view(s.token, function()
      async.on_stale(cleanup)
      async.await(port.start, cleanup)
    end, unexpected)
    port.answer(ok(1))
    s.live = false
    eq(false, ran)
  end)

  it("AS-028: runs none when the flow raises: the handler gets the defect", function()
    local async = require("lookout.async")
    local msgs, on_error = recorder()
    local s, port, ran = switch(), deferred(), false
    view(s.token, function()
      async.on_stale(function()
        ran = true
      end)
      async.await(port.start)
      error("the flow broke")
    end, on_error)
    port.answer(ok(1))
    s.live = false
    eq({ 1, false }, { #msgs, ran })
    truthy(msgs[1]:find("the flow broke", 1, true), msgs[1])
  end)

  it("an unregistered cleanup does not run; unregistering again changes nothing", function()
    local async = require("lookout.async")
    local s, port, trail = switch(), deferred(), {}
    view(s.token, function()
      local unregister = {}
      for i = 1, 3 do
        unregister[i] = async.on_stale(function()
          trail[#trail + 1] = i
        end)
      end
      unregister[2]()
      unregister[2]()
      async.await(port.start)
    end, unexpected)
    s.live = false
    port.answer(ok(1))
    eq({ 3, 1 }, trail)
  end)

  it("a cleanup may unregister another while they run", function()
    local async = require("lookout.async")
    local s, port, trail = switch(), deferred(), {}
    view(s.token, function()
      local first = async.on_stale(function()
        trail[#trail + 1] = "first"
      end)
      async.on_stale(function()
        trail[#trail + 1] = "second"
      end)
      async.on_stale(function()
        trail[#trail + 1] = "third"
        first()
      end)
      async.await(port.start)
    end, unexpected)
    s.live = false
    port.answer(ok(1))
    eq({ "third", "second" }, trail)
  end)

  it("AS-028: hands each raise in a dispose or a cleanup to the handler, and runs the others", function()
    local async = require("lookout.async")
    local msgs, on_error = recorder()
    local s, port, ran = switch(), deferred(), false
    view(s.token, function()
      async.on_stale(function()
        ran = true
      end)
      async.on_stale(function()
        error("cleanup broke")
      end)
      async.await(port.start, function()
        error("dispose broke")
      end)
    end, on_error)
    s.live = false
    port.answer(ok(1))
    eq({ 2, true }, { #msgs, ran })
    for i, needle in ipairs({ "dispose broke", "cleanup broke" }) do
      truthy(msgs[i]:find(needle, 1, true) and msgs[i]:find("stack traceback", 1, true), msgs[i])
    end
  end)

  it("on_stale raises outside a view flow, and for a cleanup that is not a function", function()
    local async = require("lookout.async")
    raises(function()
      async.on_stale(function() end)
    end, "async.view")
    local msgs, on_error = recorder()
    effect(function()
      async.on_stale(function() end)
    end, on_error)
    view(function()
      return true
    end, function()
      async.on_stale("cleanup")
    end, on_error)
    truthy(msgs[1]:find("only inside async.view", 1, true), msgs[1])
    truthy(msgs[2]:find("async.on_stale expects a function", 1, true), msgs[2])
  end)
end)

describe("async.effect", function()
  it("AS-025: runs to its end whatever happens to the token of the tab that started it", function()
    local async = require("lookout.async")
    local gens = async.Generations.new()
    local port, stored, disposed = deferred(), false, false
    view(gens:bump("tab"), function()
      effect(function()
        async.await(port.start, function()
          disposed = true
        end)
        stored = true
      end, unexpected)
    end, unexpected)
    gens:drop("tab")
    port.answer(ok(1))
    eq({ true, false }, { stored, disposed })
  end)

  ---Runs `fn` as the flow of "objects.read"; what each party saw. `cb` runs after its answer is recorded; `opts`
  ---are the flow's, its log recording unless they have one.
  local function answered_by(fn, cb, opts)
    local seen = { answers = {}, log = {}, surfaced = {} }
    with_ticks(function(queue)
      require("lookout.async").effect("objects.read", fn, function(r)
        seen.answers[#seen.answers + 1] = r
        if cb then
          cb(r)
        end
      end, vim.tbl_extend("keep", opts or {}, {
        log = function(line)
          seen.log[#seen.log + 1] = line
        end,
      }))
      for _, tick in ipairs(queue) do
        seen.surfaced[#seen.surfaced + 1] = select(2, pcall(tick))
      end
    end)
    return seen
  end

  local function local_failed(detail)
    return { ok = false, error = { kind = "local_failed", op = "objects.read", detail = detail } }
  end

  it("answers the caller with the Result the flow returns, a failed one included, and surfaces nothing", function()
    for _, r in ipairs({ ok("read"), ok(nil), local_failed("no such object") }) do
      eq({ answers = { r }, log = {}, surfaced = {} }, answered_by(function()
        return r
      end))
    end
  end)

  it("answers once the flow is over, not at an await in it", function()
    local async = require("lookout.async")
    local port, answers = deferred(), {}
    async.effect("objects.read", function()
      return async.await(port.start)
    end, function(r)
      answers[#answers + 1] = r
    end, { log = unexpected })
    eq({}, answers)
    port.answer(ok("late"))
    eq({ ok("late") }, answers)
  end)

  it("AS-028: a defect is logged, answers local_failed once, and is surfaced once", function()
    local seen = answered_by(function()
      error("first line\nsecond line", 0)
    end)
    eq({ local_failed("first line") }, seen.answers)
    eq(1, #seen.surfaced)
    truthy(seen.surfaced[1]:find("stack traceback", 1, true), seen.surfaced[1])
    eq(seen.surfaced, seen.log)
  end)

  it("a flow that returns no Result has a defect, told by its type and never its content: its caller is answered all the same", function()
    for _, case in ipairs({ { "nil", nil }, { "boolean", true }, { "table", { "a comment's body" } }, { "string", "a comment's body" } }) do
      local seen = answered_by(function()
        return case[2]
      end)
      eq({ local_failed("async.effect: the flow of objects.read returned a value of type " .. case[1] .. ", not a Result") }, seen.answers)
      eq(1, #seen.surfaced)
      eq(seen.surfaced, seen.log)
      eq(nil, seen.log[1]:find("a comment's body", 1, true), seen.log[1])
    end
  end)

  it("a defect answers what `defect` makes of its local_failed", function()
    local seen = answered_by(function()
      error("broke", 0)
    end, nil, {
      defect = function(e)
        return { ok = false, error = e, shown = true }
      end,
    })
    eq({ vim.tbl_extend("error", local_failed("broke"), { shown = true }) }, seen.answers)
    eq(1, #seen.surfaced)
    eq({ local_failed("no such object") }, answered_by(function()
      return local_failed("no such object")
    end, nil, {
      defect = function()
        error("asked about a failure the flow returned")
      end,
    }).answers)
  end)

  it("a caller raising on the flow's answer is surfaced and not answered again", function()
    local seen = answered_by(function()
      return ok(1)
    end, function()
      error("the caller broke")
    end)
    eq({ ok(1) }, seen.answers)
    eq(1, #seen.surfaced)
    truthy(seen.surfaced[1]:find("the caller broke", 1, true), seen.surfaced[1])
    eq(seen.surfaced, seen.log)
  end)

  it("a caller raising on the local_failed answer hides neither defect", function()
    local seen = answered_by(function()
      error("the flow broke")
    end, function()
      error("the caller broke")
    end)
    eq(1, #seen.answers)
    local surfaced = table.concat(seen.surfaced, "\n")
    eq(2, #seen.surfaced)
    truthy(surfaced:find("the flow broke", 1, true) and surfaced:find("the caller broke", 1, true), surfaced)
  end)

  it("AS-028: a log that raises neither leaves the caller unanswered nor hides the flow's defect", function()
    local seen = answered_by(function()
      error("the flow broke", 0)
    end, nil, {
      log = function()
        error("the log broke")
      end,
    })
    eq({ local_failed("the flow broke") }, seen.answers)
    local surfaced = table.concat(seen.surfaced, "\n")
    eq(2, #seen.surfaced)
    truthy(surfaced:find("the flow broke", 1, true) and surfaced:find("the log broke", 1, true), surfaced)
  end)

  it("raises at the call for an argument of the wrong type, and runs nothing", function()
    local async = require("lookout.async")
    local ran = false
    local function fn()
      ran = true
      return ok(nil)
    end
    local function cb() end
    local function log() end
    local here = debug.getinfo(1, "S").short_src .. ":"
    for _, case in ipairs({
      { "a string as its op, got nil", nil, fn, cb },
      { "a string as its op, got function", fn, fn, cb },
      { "a function as its flow, got string", "facts", "fn", cb },
      { "a function as its callback, got nil", "facts", fn, nil },
      { "a function as its callback, got table", "facts", fn, CALLABLE },
      { "a function as its log, got nil", "facts", fn, cb },
      { "a function as its log, got nil", "facts", fn, cb, {} },
      { "a function as its log, got table", "facts", fn, cb, { log = CALLABLE } },
      { "a function as its log, got boolean", "facts", fn, cb, { log = false } },
      { "a function as its defect, got string", "facts", fn, cb, { log = log, defect = "shown" } },
    }) do
      local good, e = pcall(function()
        async.effect(case[2], case[3], case[4], case[5])
      end)
      eq(false, good, case[1])
      truthy(tostring(e):find("async.effect expects " .. case[1], 1, true), tostring(e))
      truthy(tostring(e):find(here, 1, true), "raised at the call site, got " .. tostring(e))
    end
    eq(false, ran)
  end)
end)

describe("async.surface", function()
  it("AS-028: re-raises the message unchanged on the next tick, never in its caller", function()
    local async = require("lookout.async")
    with_ticks(function(queue)
      async.surface("boom\nstack traceback: ...")
      eq(1, #queue)
      eq({ false, "boom\nstack traceback: ..." }, { pcall(queue[1]) })
    end)
  end)
end)

describe("async.report and async.reporting", function()
  local surfaced_by = require("support.defects").surfaced_by

  it("report logs the message and surfaces it; a log that raises surfaces beside it", function()
    local async = require("lookout.async")
    local logged, log = recorder()
    eq({ "boom" }, surfaced_by(function()
      async.report(log, "boom")
    end))
    eq({ "boom" }, logged)
    local surfaced = surfaced_by(function()
      async.report(function()
        error("the log broke")
      end, "boom")
    end)
    eq(2, #surfaced)
    truthy(surfaced[1]:find("the log broke", 1, true), surfaced[1])
    eq("boom", surfaced[2])
  end)

  it("reporting hands on its arguments; a raise is logged and surfaces with its traceback, and what follows runs", function()
    local async = require("lookout.async")
    local logged, log = recorder()
    local got, after
    local surfaced = surfaced_by(function()
      async.reporting(log, function(...)
        got = { ... }
      end, 1, "two")
      async.reporting(log, error, "boom", 0)
      after = true
    end)
    eq({ { 1, "two" }, true }, { got, after })
    eq(1, #surfaced)
    eq(surfaced, logged)
    truthy(logged[1]:find("boom", 1, true) and logged[1]:find("stack traceback", 1, true), logged[1])
  end)
end)

describe("async.await", function()
  it("returns the port's answer once it arrives", function()
    local async = require("lookout.async")
    local port, got = deferred(), nil
    effect(function()
      got = async.await(port.start)
    end, unexpected)
    eq(nil, got)
    port.answer(ok("value"))
    eq(ok("value"), got)
  end)

  it("returns at once when the port answers synchronously", function()
    local async = require("lookout.async")
    local trail = {}
    effect(function()
      local r = async.await(function(cb)
        cb(ok("now"))
      end)
      trail[#trail + 1] = r.value
    end, unexpected)
    eq({ "now" }, trail)
  end)

  it("runs awaits one after another, in the order written", function()
    local async = require("lookout.async")
    local a, b, trail = deferred(), deferred(), {}
    effect(function()
      trail[#trail + 1] = async.await(a.start).value
      trail[#trail + 1] = async.await(b.start).value
    end, unexpected)
    eq(nil, b.cb, "the second port starts only after the first answers")
    a.answer(ok("a"))
    eq({ "a" }, trail)
    b.answer(ok("b"))
    eq({ "a", "b" }, trail)
  end)

  it("passes an error Result through unchanged", function()
    local async = require("lookout.async")
    local port, got = deferred(), nil
    local failure = { ok = false, error = { kind = "local_failed", op = "x", detail = "y" } }
    effect(function()
      got = async.await(port.start)
    end, unexpected)
    port.answer(failure)
    eq(failure, got)
  end)

  it("raises on a second answer after the flow resumed", function()
    local async = require("lookout.async")
    local port = deferred()
    effect(function()
      async.await(port.start)
    end, unexpected)
    port.answer(ok(1))
    raises(function()
      port.answer(ok(2))
    end, "answered twice")
  end)

  it("raises on a second synchronous answer, before the flow sees either", function()
    local async = require("lookout.async")
    local raised, seen
    effect(function()
      seen = async.await(function(cb)
        cb(ok(1))
        raised = not pcall(cb, ok(2))
      end)
    end, unexpected)
    eq(true, raised)
    eq(ok(1), seen)
  end)

  it("a second answer does not resume the flow again", function()
    local async = require("lookout.async")
    local port, resumed = deferred(), 0
    effect(function()
      async.await(port.start)
      resumed = resumed + 1
    end, unexpected)
    port.answer(ok(1))
    pcall(port.answer, ok(2))
    eq(1, resumed)
  end)

  it("raises outside a flow", function()
    local async = require("lookout.async")
    raises(function()
      async.await(function(cb)
        cb(ok(1))
      end)
    end, "only inside a flow (async.view or async.effect)")
  end)

  it("raises inside a coroutine that is not a flow", function()
    local async = require("lookout.async")
    local co = coroutine.create(function()
      async.await(function(cb)
        cb(ok(1))
      end)
    end)
    local good, e = coroutine.resume(co)
    eq(false, good)
    truthy(tostring(e):find("only inside a flow", 1, true), tostring(e))
  end)

  it("resumes from the event loop", function()
    local async = require("lookout.async")
    local got
    effect(function()
      got = async.await(function(cb)
        vim.defer_fn(function()
          cb(ok("later"))
        end, 5)
      end)
    end, unexpected)
    eq(nil, got)
    await(function()
      return got
    end, nil, "the deferred answer")
    eq(ok("later"), got)
  end)

  it("a suspended flow survives garbage collection while its port holds the callback", function()
    local async = require("lookout.async")
    local port, got = deferred(), nil
    effect(function()
      got = async.await(port.start)
    end, unexpected)
    collectgarbage("collect")
    collectgarbage("collect")
    port.answer(ok("kept"))
    eq(ok("kept"), got)
  end)

  it("keeps two flows independent", function()
    local async = require("lookout.async")
    local a, b, got = deferred(), deferred(), {}
    effect(function()
      got.a = async.await(a.start).value
    end, unexpected)
    effect(function()
      got.b = async.await(b.start).value
    end, unexpected)
    b.answer(ok("b"))
    eq({ b = "b" }, got)
    a.answer(ok("a"))
    eq({ a = "a", b = "b" }, got)
  end)
end)

describe("async.all", function()
  it("answers in input order whatever order the ports answer in", function()
    local async = require("lookout.async")
    local ports, got = { deferred(), deferred(), deferred() }, nil
    effect(function()
      got = async.all({ ports[1].start, ports[2].start, ports[3].start })
    end, unexpected)
    ports[3].answer(ok(3))
    ports[1].answer(ok(1))
    eq(nil, got, "the flow waits for every answer")
    ports[2].answer(ok(2))
    eq({ ok(1), ok(2), ok(3) }, got)
  end)

  it("starts every port before any answers", function()
    local async = require("lookout.async")
    local ports = { deferred(), deferred() }
    effect(function()
      async.all({ ports[1].start, ports[2].start })
    end, unexpected)
    truthy(ports[1].cb and ports[2].cb, "both ports were started")
  end)

  it("returns at once when every port answers synchronously", function()
    local async = require("lookout.async")
    local function now(v)
      return function(cb)
        cb(ok(v))
      end
    end
    local got
    effect(function()
      got = async.all({ now("x"), now("y") })
    end, unexpected)
    eq({ ok("x"), ok("y") }, got)
  end)

  it("returns an empty list for no ports", function()
    local async = require("lookout.async")
    local got
    effect(function()
      got = async.all({})
    end, unexpected)
    eq({}, got)
  end)

  it("raises when one port answers twice", function()
    local async = require("lookout.async")
    local ports = { deferred(), deferred() }
    effect(function()
      async.all({ ports[1].start, ports[2].start })
    end, unexpected)
    ports[1].answer(ok(1))
    raises(function()
      ports[1].answer(ok(1))
    end, "answered twice")
  end)

  it("a doubled answer never stands in for a missing one", function()
    local async = require("lookout.async")
    local ports, got = { deferred(), deferred() }, nil
    effect(function()
      got = async.all({ ports[1].start, ports[2].start })
    end, unexpected)
    ports[1].answer(ok(1))
    pcall(ports[1].answer, ok(1))
    eq(nil, got)
    ports[2].answer(ok(2))
    eq({ ok(1), ok(2) }, got)
  end)

  it("raises outside a flow", function()
    local async = require("lookout.async")
    raises(function()
      async.all({})
    end, "only inside a flow (async.view or async.effect)")
  end)

  it("a hole before the last port raises, naming the first one, and starts none (property)", function()
    local async = require("lookout.async")
    property(function(rand)
      local n = rand(2, 8)
      local holes = {}
      for i = 1, rand(1, n - 1) do
        holes[i] = rand(1, n - 1)
      end
      return { n = n, holes = holes }
    end, function(case)
      local starts, started = {}, 0
      for i = 1, case.n do
        starts[i] = function()
          started = started + 1
        end
      end
      for _, i in ipairs(case.holes) do
        starts[i] = nil
      end
      local msgs, on_error = recorder()
      effect(function()
        async.all(starts)
      end, on_error)
      eq({ 1, 0 }, { #msgs, started })
      local want = ("async.all expects a function as its port %d, got nil"):format(math.min(unpack(case.holes)))
      truthy(msgs[1]:find(want, 1, true), msgs[1])
    end)
  end)

  it("keeps input order for any answer order (property)", function()
    local async = require("lookout.async")
    property(function(rand)
      local n = rand(1, 8)
      local order = {}
      for i = 1, n do
        table.insert(order, rand(1, i), i) -- a random permutation of 1..n
      end
      return { n = n, order = order }
    end, function(case)
      local ports, starts, got = {}, {}, nil
      for i = 1, case.n do
        ports[i] = deferred()
        starts[i] = ports[i].start
      end
      effect(function()
        got = async.all(starts)
      end, unexpected)
      for _, i in ipairs(case.order) do
        eq(nil, got)
        ports[i].answer(ok(i))
      end
      local want = {}
      for i = 1, case.n do
        want[i] = ok(i)
      end
      eq(want, got)
    end)
  end)
end)

describe("async.Generations", function()
  it("a fresh token is current", function()
    local gens = require("lookout.async").Generations.new()
    local token = gens:bump(1)
    eq(true, token())
  end)

  it("bumping a key makes every earlier token of it answer false", function()
    local gens = require("lookout.async").Generations.new()
    local first = gens:bump(7)
    local second = gens:bump(7)
    local third = gens:bump(7)
    eq({ false, false, true }, { first(), second(), third() })
  end)

  it("bumping one key leaves another key's token current", function()
    local gens = require("lookout.async").Generations.new()
    local buf1 = gens:bump(1)
    gens:bump(2)
    eq(true, buf1())
  end)

  it("dropping a key makes its token answer false", function()
    local gens = require("lookout.async").Generations.new()
    local token = gens:bump("tab")
    gens:drop("tab")
    eq(false, token())
  end)

  it("a token dropped and bumped again stays false; the new one is current", function()
    local gens = require("lookout.async").Generations.new()
    local old = gens:bump(3)
    gens:drop(3)
    local new = gens:bump(3)
    eq({ false, true }, { old(), new() })
  end)

  it("dropping a key never bumped changes nothing", function()
    local gens = require("lookout.async").Generations.new()
    local token = gens:bump(1)
    gens:drop(99)
    eq(true, token())
  end)

  it("keeps two Generations independent", function()
    local Generations = require("lookout.async").Generations
    local a, b = Generations.new(), Generations.new()
    local token = a:bump(1)
    b:bump(1)
    b:drop(1)
    eq(true, token())
  end)

  it("refuses a nil key", function()
    local gens = require("lookout.async").Generations.new()
    raises(function()
      gens:bump(nil)
    end, "key")
    raises(function()
      gens:drop(nil)
    end, "key")
  end)

  it("only the last bump of a key is current (property)", function()
    local Generations = require("lookout.async").Generations
    property(function(rand)
      local ops = {}
      for i = 1, rand(1, 30) do
        ops[i] = { op = rand(1, 4) == 1 and "drop" or "bump", key = rand(1, 3) }
      end
      return ops
    end, function(ops)
      local gens, tokens, live = Generations.new(), {}, {}
      for _, step in ipairs(ops) do
        if step.op == "bump" then
          tokens[#tokens + 1] = { key = step.key, token = gens:bump(step.key) }
          live[step.key] = #tokens
        else
          gens:drop(step.key)
          live[step.key] = nil
        end
      end
      for i, t in ipairs(tokens) do
        eq(live[t.key] == i, t.token(), ("token %d of key %s"):format(i, tostring(t.key)))
      end
    end)
  end)
end)

describe("async.lane", function()
  it("gives one turn at a time, in the order asked for, the next one inside the last one's done", function()
    local lane, started, ends = require("lookout.async").lane(), {}, {}
    for i = 1, 3 do
      lane(function(done)
        started[#started + 1], ends[i] = i, done
      end)
    end
    eq({ 1 }, started)
    ends[1]()
    eq({ 1, 2 }, started)
    ends[2]()
    ends[3]()
    lane(function(done)
      started[#started + 1] = 4
      done()
    end)
    eq({ 1, 2, 3, 4 }, started)
  end)

  it("a turn over twice raises, and starts nothing", function()
    local lane, started, first = require("lookout.async").lane(), {}, nil
    lane(function(done)
      first = done
    end)
    lane(function()
      started[#started + 1] = 2
    end)
    lane(function()
      started[#started + 1] = 3
    end)
    first()
    raises(first, "twice")
    eq({ 2 }, started)
  end)

  it("refuses a turn that is no function", function()
    raises(function()
      require("lookout.async").lane()({})
    end, "async.lane expects a function")
  end)
end)

describe("async.surfacing", function()
  it("calls the function with its arguments, and surfaces a raise with its traceback, going on after it", function()
    local async = require("lookout.async")
    local surfaced, got = {}, nil
    require("support.patch").with_patched(require("support.patch").field(async, "surface", function(msg)
      surfaced[#surfaced + 1] = msg
    end), function()
      async.surfacing(function(...)
        got = { ... }
      end, 1, "two")
      async.surfacing(function(what)
        error(what .. " exploded")
      end, "it")
    end)
    eq({ 1, "two" }, got)
    eq(1, #surfaced)
    truthy(surfaced[1]:find("it exploded", 1, true) and surfaced[1]:find("stack traceback", 1, true), surfaced[1])
  end)
end)
