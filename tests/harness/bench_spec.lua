-- tests/support/bench.lua: nearest-rank p95, the capped sampler with early stop, the benchmark world.
local bench = require("support.bench")
local gh = require("support.gh")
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
  local function after_ms(ms, fn)
    vim.defer_fn(fn, ms)
  end

  it("times from just before the dispatch to the User event, after warm-ups", function()
    local dispatched = 0
    local r = bench.measure({
      label = "event",
      budget_ms = 200,
      event = "LookoutBenchHarness",
      match = function(ev)
        return ev.data and ev.data.what == "panel"
      end,
      dispatch = function()
        dispatched = dispatched + 1
        after_ms(5, function()
          vim.api.nvim_exec_autocmds("User", { pattern = "LookoutBenchHarness", data = { what = "other" } })
        end)
        after_ms(20, function()
          vim.api.nvim_exec_autocmds("User", { pattern = "LookoutBenchHarness", data = { what = "panel" } })
        end)
      end,
      samples = 5,
    })
    eq(3 + 5, dispatched)
    eq(5, #r.samples)
    for _, ms in ipairs(r.samples) do
      truthy(ms >= 19 and ms < 120, ("sample %.1f ms"):format(ms))
    end
    eq(false, r.breached)
    truthy(r.p95 >= 19)
    bench.assert_budget(r)
    eq(0, #vim.api.nvim_get_autocmds({ event = "User", pattern = "LookoutBenchHarness" }), "listeners removed")
  end)

  it("times callback-style calls to done(), subtracting a configured pause", function()
    local r = bench.measure({
      label = "done",
      budget_ms = 100,
      subtract_ms = 30,
      dispatch = function(done)
        after_ms(40, done)
      end,
      warmups = 0,
      samples = 3,
    })
    for _, ms in ipairs(r.samples) do
      truthy(ms >= 9 and ms < 60, ("sample %.1f ms"):format(ms))
    end
  end)

  it("caps each sample at twice the budget and stops at the second over-budget sample", function()
    local calls = 0
    local t0 = vim.uv.hrtime()
    local r = bench.measure({
      label = "never answers",
      budget_ms = 10,
      dispatch = function()
        calls = calls + 1
      end,
    })
    local elapsed = (vim.uv.hrtime() - t0) / 1e6
    eq(3 + 2, calls, "3 warm-ups, then stop at the second over-budget sample")
    eq({ 20, 20 }, r.samples)
    eq({ 1, 2 }, r.capped)
    eq({ true, true, nil }, { r.stopped_early, r.breached, r.p95 })
    truthy(elapsed < 1000, ("took %.0f ms"):format(elapsed))
    local ok, e = pcall(bench.assert_budget, r)
    eq(false, ok)
    truthy(tostring(e):find("never answers: stopped at the second over-budget sample of 2, budget 10 ms; samples (ms): >20.0, >20.0", 1, true), e)
  end)

  it("fails a breached p95 with the p95 and every sample", function()
    local i = 0
    local r = bench.measure({
      label = "slow once",
      budget_ms = 15,
      warmups = 0,
      dispatch = function(done)
        i = i + 1
        if i == 20 then
          after_ms(25, done)
        else
          done()
        end
      end,
    })
    eq({ false, false, 1 }, { r.stopped_early, r.breached, r.over }, "one outlier of 20 is absorbed")
    bench.assert_budget(r)
    i = 0
    local r2 = bench.measure({
      label = "slow twice at the end",
      budget_ms = 15,
      warmups = 0,
      dispatch = function(done)
        i = i + 1
        if i >= 19 then
          after_ms(25, done)
        else
          done()
        end
      end,
    })
    eq({ false, true, 20 }, { r2.stopped_early, r2.breached, #r2.samples })
    local ok, e = pcall(bench.assert_budget, r2)
    eq(false, ok)
    truthy(tostring(e):find("^.-slow twice at the end: p95 %d+%.%d ms, budget 15 ms; samples %(ms%): "), e)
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
    bench.scenario(w, { index_op = "OpenPrs", detail_op = "PrDetail" })
    local function ask(op, vars)
      local body = vim.json.encode({ query = ("query %s { x }"):format(op), variables = vars })
      local t0 = vim.uv.hrtime()
      local res = vim.system({ "gh", "api", "graphql", "--input", "-" }, { stdin = body, text = true }):wait()
      return vim.json.decode(res.stdout), (vim.uv.hrtime() - t0) / 1e6
    end
    for _ = 1, 2 do
      local p1, ms = ask("OpenPrs", { after = vim.NIL })
      local prs = p1.data.repository.pullRequests
      eq({ 200, true, 100 }, { prs.totalCount, prs.pageInfo.hasNextPage, #prs.nodes })
      truthy(ms < 500, ("page 1 took %.0f ms"):format(ms))
      local p2 = ask("OpenPrs", { after = prs.pageInfo.endCursor }).data.repository.pullRequests
      eq({ false, 100, 101 }, { p2.pageInfo.hasNextPage, #p2.nodes, p2.nodes[1].number })
    end
    local d = ask("PrDetail", { number = 5 }).data.repository.pullRequest
    eq({ 5, w.model.prs[5].head_oid, 25 }, { d.number, d.headRefOid, d.files.totalCount })
    eq(4, gh.count("OpenPrs"))
  end)
end)
