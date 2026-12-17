-- async (AD-2): sequential flows over callback ports, and generation tokens for discarding stale work.
-- Ports answer a callback exactly once with a lookout.Result; `await` suspends the flow until then.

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

local function raises(fn, needle)
  local good, e = pcall(fn)
  truthy(not good, "expected an error")
  truthy(tostring(e):find(needle, 1, true), ("expected an error containing %q, got %q"):format(needle, tostring(e)))
end

describe("async.run", function()
  it("runs the flow at once up to its first await", function()
    local async = require("lookout.async")
    local trail = {}
    async.run(function()
      trail[#trail + 1] = "start"
      async.await(deferred().start)
      trail[#trail + 1] = "after"
    end)
    eq({ "start" }, trail)
  end)

  it("passes a Lua error raised before any await to on_error", function()
    local async = require("lookout.async")
    local got
    async.run(function()
      error("boom before")
    end, function(msg)
      got = msg
    end)
    truthy(got and got:find("boom before", 1, true), "on_error got " .. tostring(got))
  end)

  it("passes a Lua error raised after a resumed await to on_error", function()
    local async = require("lookout.async")
    local port, got = deferred(), nil
    async.run(function()
      async.await(port.start)
      error("boom after")
    end, function(msg)
      got = msg
    end)
    eq(nil, got)
    port.answer(ok(1))
    truthy(got and got:find("boom after", 1, true), "on_error got " .. tostring(got))
  end)

  it("hands on_error a traceback of the flow", function()
    local async = require("lookout.async")
    local got
    async.run(function()
      error("traced")
    end, function(msg)
      got = msg
    end)
    truthy(got:find("stack traceback", 1, true), "on_error got " .. tostring(got))
  end)

  it("raises the flow's error to the caller when there is no on_error", function()
    local async = require("lookout.async")
    raises(function()
      async.run(function()
        error("unhandled")
      end)
    end, "unhandled")
  end)

  it("raises a resumed flow's error to the answering port when there is no on_error", function()
    local async = require("lookout.async")
    local port = deferred()
    async.run(function()
      async.await(port.start)
      error("late unhandled")
    end)
    raises(function()
      port.answer(ok(1))
    end, "late unhandled")
  end)

  it("refuses a flow that is not a function", function()
    local async = require("lookout.async")
    raises(function()
      async.run("not a function")
    end, "async.run")
  end)
end)

describe("async.await", function()
  it("returns the port's answer once it arrives", function()
    local async = require("lookout.async")
    local port, got = deferred(), nil
    async.run(function()
      got = async.await(port.start)
    end)
    eq(nil, got)
    port.answer(ok("value"))
    eq(ok("value"), got)
  end)

  it("returns at once when the port answers synchronously", function()
    local async = require("lookout.async")
    local trail = {}
    async.run(function()
      local r = async.await(function(cb)
        cb(ok("now"))
      end)
      trail[#trail + 1] = r.value
    end)
    eq({ "now" }, trail)
  end)

  it("runs awaits one after another, in the order written", function()
    local async = require("lookout.async")
    local a, b, trail = deferred(), deferred(), {}
    async.run(function()
      trail[#trail + 1] = async.await(a.start).value
      trail[#trail + 1] = async.await(b.start).value
    end)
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
    async.run(function()
      got = async.await(port.start)
    end)
    port.answer(failure)
    eq(failure, got)
  end)

  it("raises on a second answer after the flow resumed", function()
    local async = require("lookout.async")
    local port = deferred()
    async.run(function()
      async.await(port.start)
    end)
    port.answer(ok(1))
    raises(function()
      port.answer(ok(2))
    end, "answered twice")
  end)

  it("raises on a second synchronous answer, before the flow sees either", function()
    local async = require("lookout.async")
    local raised, seen
    async.run(function()
      seen = async.await(function(cb)
        cb(ok(1))
        raised = not pcall(cb, ok(2))
      end)
    end)
    eq(true, raised)
    eq(ok(1), seen)
  end)

  it("a second answer does not resume the flow again", function()
    local async = require("lookout.async")
    local port, resumed = deferred(), 0
    async.run(function()
      async.await(port.start)
      resumed = resumed + 1
    end)
    port.answer(ok(1))
    pcall(port.answer, ok(2))
    eq(1, resumed)
  end)

  it("raises outside async.run", function()
    local async = require("lookout.async")
    raises(function()
      async.await(function(cb)
        cb(ok(1))
      end)
    end, "async.run")
  end)

  it("raises inside a coroutine async.run did not start", function()
    local async = require("lookout.async")
    local co = coroutine.create(function()
      async.await(function(cb)
        cb(ok(1))
      end)
    end)
    local good, e = coroutine.resume(co)
    eq(false, good)
    truthy(tostring(e):find("async.run", 1, true), tostring(e))
  end)

  it("resumes from the event loop", function()
    local async = require("lookout.async")
    local got
    async.run(function()
      got = async.await(function(cb)
        vim.defer_fn(function()
          cb(ok("later"))
        end, 5)
      end)
    end)
    eq(nil, got)
    await(function()
      return got
    end, nil, "the deferred answer")
    eq(ok("later"), got)
  end)

  it("a suspended flow survives garbage collection while its port holds the callback", function()
    local async = require("lookout.async")
    local port, got = deferred(), nil
    async.run(function()
      got = async.await(port.start)
    end)
    collectgarbage("collect")
    collectgarbage("collect")
    port.answer(ok("kept"))
    eq(ok("kept"), got)
  end)

  it("keeps two flows independent", function()
    local async = require("lookout.async")
    local a, b, got = deferred(), deferred(), {}
    async.run(function()
      got.a = async.await(a.start).value
    end)
    async.run(function()
      got.b = async.await(b.start).value
    end)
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
    async.run(function()
      got = async.all({ ports[1].start, ports[2].start, ports[3].start })
    end)
    ports[3].answer(ok(3))
    ports[1].answer(ok(1))
    eq(nil, got, "the flow waits for every answer")
    ports[2].answer(ok(2))
    eq({ ok(1), ok(2), ok(3) }, got)
  end)

  it("starts every port before any answers", function()
    local async = require("lookout.async")
    local ports = { deferred(), deferred() }
    async.run(function()
      async.all({ ports[1].start, ports[2].start })
    end)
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
    async.run(function()
      got = async.all({ now("x"), now("y") })
    end)
    eq({ ok("x"), ok("y") }, got)
  end)

  it("returns an empty list for no ports", function()
    local async = require("lookout.async")
    local got
    async.run(function()
      got = async.all({})
    end)
    eq({}, got)
  end)

  it("raises when one port answers twice", function()
    local async = require("lookout.async")
    local ports = { deferred(), deferred() }
    async.run(function()
      async.all({ ports[1].start, ports[2].start })
    end)
    ports[1].answer(ok(1))
    raises(function()
      ports[1].answer(ok(1))
    end, "answered twice")
  end)

  it("a doubled answer never stands in for a missing one", function()
    local async = require("lookout.async")
    local ports, got = { deferred(), deferred() }, nil
    async.run(function()
      got = async.all({ ports[1].start, ports[2].start })
    end)
    ports[1].answer(ok(1))
    pcall(ports[1].answer, ok(1))
    eq(nil, got)
    ports[2].answer(ok(2))
    eq({ ok(1), ok(2) }, got)
  end)

  it("raises outside async.run", function()
    local async = require("lookout.async")
    raises(function()
      async.all({})
    end, "async.run")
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
      async.run(function()
        got = async.all(starts)
      end)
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
