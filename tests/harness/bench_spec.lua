-- tests/support/bench.lua: nearest-rank p95, the capped sampler with early stop, the benchmark world.
local bench = require("support.bench")
local gh = require("support.gh")
local patch = require("support.patch")
local world = require("support.world")

describe("bench.p95", function()
  it("is the 19th of 20 sorted samples (nearest rank)", function()
    local samples = {}
    for i = 1, 20 do
      samples[i] = (i * 7) % 20 + 1 -- 1..20, shuffled
    end
    eq(19, bench.p95(samples))
    eq(5, bench.p95({ 5 }))
    eq(10, bench.p95({ 10, 1 }))
    eq(95, bench.p95(vim.fn.range(1, 100)))
    eq(96, bench.p95(vim.fn.range(1, 101)))
  end)

  it("properties: an element of the samples, ceil(0.95 n) of them at or below it, input untouched", function()
    property(function(rand)
      local n = rand(1, 60)
      local s = {}
      for i = 1, n do
        s[i] = rand(0, 1000) / 10
      end
      return s
    end, function(s)
      local copy = vim.deepcopy(s)
      local p = bench.p95(s)
      eq(copy, s, "samples unchanged")
      truthy(vim.tbl_contains(s, p))
      local at_or_below, below = 0, 0
      for _, x in ipairs(s) do
        at_or_below = at_or_below + (x <= p and 1 or 0)
        below = below + (x < p and 1 or 0)
      end
      local rank = math.ceil(0.95 * #s - 1e-9)
      truthy(at_or_below >= rank and below < rank, ("rank %d of %d"):format(rank, #s))
    end)
  end)
end)

describe("bench.measure", function()
  local function now_ms()
    return vim.uv.hrtime() / 1e6
  end

  ---The clock readings each measured sample is bracketed by: just before measure's own t0 (its untimed
  ---`before`), the dispatch's start, and either side of the call that ends the sample. Bounds from these
  ---hold however loaded the machine is, where a fixed wall-clock ceiling does not.
  local function clocked()
    local c = { samples = {} }
    function c.before(_, warmup)
      c.current = { before = now_ms() }
      if not warmup then
        c.samples[#c.samples + 1] = c.current
      end
    end
    function c.dispatched()
      c.current.dispatch = now_ms()
    end
    function c.ending(fn)
      local s = c.current
      return function()
        s.end_from = now_ms()
        fn()
        s.end_to = now_ms()
      end
    end
    ---Asserts sample i lies between the earliest and latest t0-to-end it could be, minus `subtract`.
    function c.brackets(r, subtract)
      eq(#c.samples, #r.samples)
      for i, s in ipairs(c.samples) do
        local lo, hi = s.end_from - s.dispatch - subtract, s.end_to - s.before - subtract
        truthy(r.samples[i] >= lo and r.samples[i] <= hi, ("sample %.2f ms outside [%.2f, %.2f]"):format(r.samples[i], lo, hi))
      end
    end
    return c
  end

  ---bench.measure on a clock that stands still but for the dispatches, sample i's taking `ms_of(i)`: what these cases
  ---check is the verdict on known samples, which a loaded machine must not change.
  ---@param spec table  a lookout.bench.Spec without `dispatch`
  ---@param ms_of fun(i: integer): number
  ---@return lookout.bench.Result
  local function measured(spec, ms_of)
    local ns, i = 0, 0
    local function dispatch(done)
      i = i + 1
      ns = ns + ms_of(i) * 1e6
      done()
    end
    return patch.with_patched(patch.field(vim.uv, "hrtime", function()
      return ns
    end), function()
      return bench.measure(vim.tbl_extend("error", spec, { dispatch = dispatch, warmups = 0 }))
    end)
  end

  it("times a timer the dispatch starts from the dispatch, however long the loop has not run", function()
    local r = bench.measure({
      load = 1,
      label = "late loop",
      budget_ms = 200,
      warmups = 0,
      samples = 1,
      before = function()
        local t0 = now_ms()
        while now_ms() - t0 < 40 do -- the loop does not run, so its cached time falls behind
        end
      end,
      dispatch = function(done)
        vim.defer_fn(done, 25)
      end,
    })
    -- the loop counts whole ms, on Linux from a coarse clock 1 ms behind at most: a timer may be 2 ms early, where
    -- one counted from before the 40 ms above is over at once
    truthy(r.samples[1] >= 20, ("a 25 ms timer measured %.1f ms"):format(r.samples[1]))
  end)

  it("times from just before the dispatch to the User event, after warm-ups", function()
    local dispatched = 0
    local c = clocked()
    local r = bench.measure({
      load = 1,
      label = "event",
      budget_ms = 200,
      event = "LookoutBenchHarness",
      match = function(ev)
        return ev.data and ev.data.what == "panel"
      end,
      before = c.before,
      dispatch = function()
        c.dispatched()
        dispatched = dispatched + 1
        vim.defer_fn(function()
          vim.api.nvim_exec_autocmds("User", { pattern = "LookoutBenchHarness", data = { what = "other" } })
        end, 5)
        vim.defer_fn(c.ending(function()
          vim.api.nvim_exec_autocmds("User", { pattern = "LookoutBenchHarness", data = { what = "panel" } })
        end), 20)
      end,
      samples = 5,
    })
    eq(3 + 5, dispatched)
    eq(5, #r.samples)
    eq({}, r.capped, "every sample ended at an event")
    -- bracketed by the panel event's firing, so none ended at the earlier "other" event
    c.brackets(r, 0)
    eq(false, r.breached)
    eq(bench.p95(r.samples), r.p95)
    bench.assert_budget(r)
    eq(0, #vim.api.nvim_get_autocmds({ event = "User", pattern = "LookoutBenchHarness" }), "listeners removed")
  end)

  it("times callback-style calls to done(), subtracting a configured pause", function()
    local c = clocked()
    local r = bench.measure({
      load = 1,
      label = "done",
      budget_ms = 100,
      subtract_ms = 30,
      before = c.before,
      dispatch = function(done)
        c.dispatched()
        vim.defer_fn(c.ending(done), 40)
      end,
      warmups = 0,
      samples = 3,
    })
    eq({}, r.capped)
    c.brackets(r, 30) -- each sample is its time to done() less exactly the 30 ms configured
  end)

  it("waits out a warm-up slower than the cap, so no sample joins the work it started", function()
    local filled, waiting = false, {}
    local r = bench.measure({
      label = "a cache its first warm-up fills",
      budget_ms = 10,
      dispatch = function(done)
        if filled then
          return done()
        end
        waiting[#waiting + 1] = done
        if #waiting == 1 then
          vim.defer_fn(function()
            filled = true
            for _, d in ipairs(waiting) do
              d()
            end
          end, 12 * 10 * require("support.budget").load()) -- past the caps of all three warm-ups and two samples
        end
      end,
    })
    eq({ 1, 20 }, { #waiting, #r.samples }, "only the first warm-up met the empty cache: " .. bench.describe(r))
    bench.assert_budget(r)
  end)

  it("caps each sample at twice the budget and stops at the second over-budget sample", function()
    local calls = 0
    local t0 = vim.uv.hrtime()
    local r = patch.with_patched(patch.field(require("support.budget"), "WAIT_MS", 50), function()
      return bench.measure({
        load = 1,
        label = "never answers",
        budget_ms = 10,
        dispatch = function()
          calls = calls + 1
        end,
      })
    end)
    local elapsed = (vim.uv.hrtime() - t0) / 1e6
    eq(1 + 2, calls, "no warm-up after one that never ends, then stop at the second over-budget sample")
    eq({ 20, 20 }, r.samples)
    eq({ 1, 2 }, r.capped)
    eq({ true, true, nil }, { r.stopped_early, r.breached, r.p95 })
    -- a warm-up's wait of 50 ms and two capped ones of 20 ms, with a bounded wait's headroom for a loaded machine
    truthy(elapsed < 50 + 2 * 20 + world.WAIT_MS, ("took %.0f ms"):format(elapsed))
    local ok, e = pcall(bench.assert_budget, r)
    eq(false, ok)
    truthy(tostring(e):find("never answers: stopped at the second over-budget sample of 2, budget 10 ms; samples (ms): >20.0, >20.0", 1, true), e)
  end)

  it("fails a breached p95 with the p95 and every sample", function()
    local r = measured({ load = 1, label = "slow once", budget_ms = 15 }, function(i)
      return i == 20 and 25 or 1
    end)
    eq({ false, false, 1 }, { r.stopped_early, r.breached, r.over }, "one outlier of 20 is absorbed")
    bench.assert_budget(r)
    local r2 = measured({ load = 1, label = "slow twice at the end", budget_ms = 15 }, function(i)
      return i >= 19 and 25 or 1
    end)
    eq({ false, true, 20 }, { r2.stopped_early, r2.breached, #r2.samples })
    local ok, e = pcall(bench.assert_budget, r2)
    eq(false, ok)
    truthy(tostring(e):find("slow twice at the end: p95 25.0 ms, budget 15 ms; samples (ms): " .. ("1.0, "):rep(18) .. "25.0, 25.0", 1, true), e)
  end)

  it("judges against the budget times the host-load factor, and names both when they differ", function()
    local r = measured({ label = "loaded", budget_ms = 10, load = 3, samples = 5 }, function()
      return 15 -- over the declared 10 ms, well under the 30 ms a 3x load allows
    end)
    eq({ 10, 30, false, {} }, { r.budget_ms, r.limit_ms, r.breached, r.capped })
    local r2 = bench.measure({
      label = "too slow even loaded",
      budget_ms = 10,
      load = 3,
      warmups = 0,
      dispatch = function() end,
    })
    eq({ 60, 60 }, r2.samples, "each sample capped at twice the scaled limit")
    local ok, e = pcall(bench.assert_budget, r2)
    eq(false, ok)
    truthy(tostring(e):find("budget 10 ms (30 ms on this host's load); samples (ms): >60.0, >60.0", 1, true), e)
    eq(false, (pcall(bench.measure, { budget_ms = 10, load = 0.5, dispatch = function() end })), "a load under 1 is refused")
  end)

  it("defaults the load factor to support.budget.load()", function()
    local r = bench.measure({ budget_ms = 50, warmups = 0, samples = 1, dispatch = function(done)
      done()
    end })
    eq(50 * require("support.budget").load(), r.limit_ms)
  end)
end)

describe("bench world", function()
  it("builds the AD-16 world with fast-import: 200 PR heads on origin, a main-only working clone", function()
    local w = bench.world()
    local r, model = w.repo, w.model
    eq(2000, #vim.fn.readfile(r:path(bench.BIG)))
    eq(200, #model.prs)
    local heads = r:origin_git({ "for-each-ref", "--format=%(objectname)", "refs/pull/" })
    eq(200, #vim.split(vim.trim(heads), "\n"))
    eq(model.prs[1].head_oid, vim.trim(r:origin_git({ "rev-parse", "refs/pull/1/head" })))
    eq(r:rev("HEAD"), model.prs[1].base_oid)
    -- the five touching PRs change only big.lua's own region; PR 5 is the 25-file PR
    for _, n in ipairs(bench.TOUCHING) do
      local numstat = r:origin_git({ "diff", "--numstat", model.prs[n].base_oid, model.prs[n].head_oid, "--", bench.BIG })
      eq(("13\t10\t%s\n"):format(bench.BIG), numstat, "PR " .. n)
    end
    local wide = vim.split(vim.trim(r:origin_git({ "diff", "--name-only", model.prs[bench.WIDE_PR].base_oid, model.prs[bench.WIDE_PR].head_oid })), "\n")
    eq(25, #wide)
    eq(25, #model.prs[bench.WIDE_PR].files)
    eq("", r:origin_git({ "diff", "--name-only", model.prs[6].base_oid, model.prs[6].head_oid, "--", bench.BIG }))
    -- the working clone has main only: PR objects arrive by fetch
    local _, code = r:query({ "cat-file", "-e", model.prs[1].head_oid }, { allow_failure = true })
    truthy(code ~= 0)
    eq("", r:query({ "status", "--porcelain" }))
  end)

  it("builds once per run and hands out distinct copies with the same model, whichever spec asked first", function()
    local w1, w2 = bench.world(), bench.world()
    eq(1, world.builds("bench"), "bench template builds this run")
    truthy(w1.repo.dir ~= w2.repo.dir and w1.repo.origin ~= w2.repo.origin, "distinct copies")
    eq(w1.model, w2.model)
    eq(w1.model.prs[200].head_oid, vim.trim(w2.repo:origin_git({ "rev-parse", "refs/pull/200/head" })))
    eq(w1.repo:rev("HEAD"), w2.repo:rev("HEAD"))
    eq(0, world.builds("bench-never-asked"))
  end)

  it("serves the 200-PR index as two undelayed pages and each PR's detail", function()
    local w = bench.world()
    local paths = bench.scenario(w, { index_op = "OpenPrs", detail_op = "PrDetail" })
    -- undelayed: no response the stand-in serves carries a delay (a wall-clock ceiling would only
    -- measure the machine's load)
    for op, responses in pairs(vim.json.decode(gh.read(paths.path)).responses) do
      for _, response in ipairs(responses) do
        eq(nil, response.delay_ms, op .. " responses are undelayed")
      end
    end
    local function ask(op, vars)
      local body = vim.json.encode({ query = ("query %s { x }"):format(op), variables = vars })
      local res = require("support.system").run({ "gh", "api", "graphql", "--input", "-" }, { stdin = body }):wait()
      return vim.json.decode(res.stdout)
    end
    for _ = 1, 2 do
      local p1 = ask("OpenPrs", { after = vim.NIL })
      local prs = p1.data.repository.pullRequests
      eq({ 200, true, 100 }, { prs.totalCount, prs.pageInfo.hasNextPage, #prs.nodes })
      local p2 = ask("OpenPrs", { after = prs.pageInfo.endCursor }).data.repository.pullRequests
      eq({ false, 100, 101 }, { p2.pageInfo.hasNextPage, #p2.nodes, p2.nodes[1].number })
    end
    local d = ask("PrDetail", { number = 5 }).data.repository.pullRequest
    eq({ 5, w.model.prs[5].head_oid, 25 }, { d.number, d.headRefOid, d.files.totalCount })
    eq(4, gh.count("OpenPrs"))
  end)
end)
