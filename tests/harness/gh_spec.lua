-- The stand-in gh (tests/support/bin/gh) and its model (tests/support/gh.lua).
local world = require("support.world")
local gh = require("support.gh")
local system = require("support.system")

---Runs the gh on PATH (the stand-in); `stdin` goes to `--input -`; past `timeout` it gets SIGTERM, as
---vim.system's timeout sends (support.system: its output read whole on every Neovim).
local function run_gh(args, stdin, timeout)
  local t0 = vim.uv.hrtime()
  local r = system.run(vim.list_extend({ "gh" }, args), { stdin = stdin, timeout = timeout }):wait()
  return r, (vim.uv.hrtime() - t0) / 1e6
end

local function graphql(body, timeout)
  return run_gh({ "api", "graphql", "--input", "-" }, vim.json.encode(body), timeout)
end

describe("gh model (pure)", function()
  it("names operations by operationName, the declared name, or the first field", function()
    eq("Given", gh.operation_name({ operationName = "Given", query = "query Other { x }" }))
    eq("OpenPrs", gh.operation_name({ query = "# list\nquery OpenPrs($after: String) { repository { id } }" }))
    eq("SubmitReview", gh.operation_name({ query = "mutation SubmitReview($input: X!) { addPullRequestReview(input: $input) { clientMutationId } }" }))
    eq("addPullRequestReview", gh.operation_name({ query = "mutation { addPullRequestReview(input: {}) { x } }" }))
    eq("viewer", gh.operation_name({ query = "{ viewer { login } }" }))
    eq(nil, gh.operation_name("not a table"))
  end)

  it("keys calls by operationName, REST path or command words", function()
    eq({ key = "Q", operationName = "Q", variables = { a = 1 } }, gh.request({ "api", "graphql", "--hostname", "ghe.example", "--input", "-" }, '{"query":"query Q { x }","variables":{"a":1}}'))
    eq("repos/o/r/pulls/1/reviews", gh.request({ "api", "-X", "GET", "/repos/o/r/pulls/1/reviews" }).key)
    eq("auth status", gh.request({ "auth", "status", "--hostname", "github.com" }).key)
    eq("repo view", gh.request({ "repo", "view", "--json", "parent" }).key)
    eq(true, gh.reads_stdin({ "api", "graphql", "--input", "-" }))
    eq(false, gh.reads_stdin({ "auth", "status" }))
  end)

  it("matches `when` against variables (vim.NIL: absent or null)", function()
    eq(true, gh.matches(nil, { a = 1 }))
    eq(true, gh.matches({ a = 1 }, { a = 1, b = 2 }))
    eq(false, gh.matches({ a = 1 }, { a = 2 }))
    eq(true, gh.matches({ after = vim.NIL }, {}))
    eq(true, gh.matches({ after = vim.NIL }, { after = vim.NIL }))
    eq(false, gh.matches({ after = vim.NIL }, { after = "c" }))
    eq(true, gh.matches({ input = { event = "APPROVE" } }, { input = { event = "APPROVE", body = "x" } }))
  end)

  it("selects the first unconsumed matching response; repeats are never consumed", function()
    local queue = { { stdout = "a" }, { stdout = "b", when = { n = 2 } }, { stdout = "c", repeats = true } }
    eq(1, gh.select(queue, {}, { n = 2 }))
    eq(2, gh.select(queue, { [1] = true }, { n = 2 }))
    eq(3, gh.select(queue, { [1] = true }, { n = 1 }))
    eq(3, gh.select(queue, { [1] = true, [2] = true, [3] = true }, {}))
    eq(nil, gh.select({ { stdout = "a" } }, { [1] = true }, {}))
  end)

  it("expands templates: whole-string paths keep their type, ${} interpolates", function()
    local ctx = { variables = { input = { body = "@/etc/hostname", n = 3, flags = { 1, 2 } } }, now = "2026-12-11T00:00:00Z", seq = 4 }
    eq(
      { body = "@/etc/hostname", n = 3, flags = { 1, 2 }, id = "R_4", at = "2026-12-11T00:00:00Z", none = vim.NIL, lit = "x" },
      gh.expand({ body = "$variables.input.body", n = "$variables.input.n", flags = "$variables.input.flags", id = "R_${seq}", at = "$now", none = "$variables.missing", lit = "x" }, ctx)
    )
  end)

  it("properties: respond consumes in order and keeps the state it was given", function()
    property(function(rand)
      return { n = rand(1, 6), calls = rand(1, 9) }
    end, function(case)
      local queue = {}
      for i = 1, case.n do
        queue[i] = { stdout = tostring(i) }
      end
      local scenario = { responses = { K = queue } }
      local state = gh.empty_state()
      for call = 1, case.calls do
        local before = vim.deepcopy(state)
        local out = gh.respond(scenario, state, { key = "K" }, { now = "t", argv = {} })
        eq(before, state, "input state unchanged")
        if call <= case.n then
          eq(tostring(call), out.answer.stdout)
          eq(0, out.answer.exit)
        else
          eq(1, out.answer.exit)
        end
        eq(call, out.state.seq)
        state = out.state
      end
    end)
  end)
end)

describe("stand-in gh", function()
  it("is the gh on PATH and answers a queued GraphQL op from the stdin JSON, logging the call", function()
    eq(world.BIN .. "/gh", vim.fn.exepath("gh"))
    gh.scenario({ responses = {
      OpenPrs = { { stdout = { data = { page = 1 } } }, { stdout = "second\n", stderr = "warn\n", exit = 0 } },
    } })
    local body = { query = "query OpenPrs($after: String) { x }", variables = { after = vim.NIL, owner = "o", n = 123, flag = true, text = "@x" } }
    local r1 = graphql(body)
    eq(0, r1.code, r1.stderr)
    eq({ data = { page = 1 } }, vim.json.decode(r1.stdout))
    local r2 = graphql(body)
    eq({ "second\n", "warn\n" }, { r2.stdout, r2.stderr })
    local r3 = graphql(body)
    eq(1, r3.code)
    truthy(r3.stderr:find('no response for "OpenPrs"', 1, true), r3.stderr)
    local calls = gh.calls()
    eq(3, #calls)
    eq({ "api", "graphql", "--input", "-" }, calls[1].argv)
    eq(vim.json.encode(body), calls[1].stdin)
    eq("OpenPrs", calls[1].operationName)
    eq({ after = vim.NIL, owner = "o", n = 123, flag = true, text = "@x" }, calls[1].variables)
    eq({ 1, 2 }, { calls[1].response, calls[2].response })
    eq(nil, calls[3].response)
    eq(3, gh.count("OpenPrs"))
    eq(0, gh.count("Other"))
  end)

  it("answers by `when`, repeats, and reads stdout_file relative to the repository root", function()
    local dir = world.tmpdir("gh-file")
    local fd = assert(io.open(dir .. "/page.json", "wb"))
    fd:write('{"from":"file"}')
    fd:close()
    gh.scenario({ responses = {
      Page = {
        { stdout = "two", when = { after = "c1" }, repeats = true },
        { stdout_file = dir .. "/page.json", repeats = true },
      },
      Rel = { stdout_file = "tests/harness/fixtures/pass_spec.lua" },
    } })
    for _ = 1, 3 do
      eq('{"from":"file"}', graphql({ query = "query Page { x }", variables = {} }).stdout)
      eq("two", graphql({ query = "query Page { x }", variables = { after = "c1" } }).stdout)
    end
    truthy(graphql({ query = "query Rel { x }" }).stdout:find("fixture passes", 1, true))
  end)

  it("honours delay_ms and exit codes", function()
    gh.scenario({ responses = { Slow = { stdout = "late", delay_ms = 300 }, Fail = { stderr = "HTTP 502", exit = 7 } } })
    local slow, ms = graphql({ query = "query Slow { x }" })
    eq("late", slow.stdout)
    truthy(ms >= 300, ("answered after %.0f ms"):format(ms))
    local fail = graphql({ query = "query Fail { x }" })
    eq({ 7, "HTTP 502" }, { fail.code, fail.stderr })
  end)

  it("ends at once when stopped during its delay (SIGTERM, as vim.system's timeout sends)", function()
    gh.scenario({ responses = { Hang = { stdout = "never", delay_ms = 1500 } } })
    local r, ms = graphql({ query = "query Hang { x }" }, 200)
    eq(124, r.code)
    truthy(ms < 1000, ("stopped after %.0f ms"):format(ms))
  end)

  it("appends to server state before its delay and exit; stdout_state answers from it", function()
    gh.scenario({ responses = {
      SubmitReview = {
        { delay_ms = 1500, append = { to = "reviews", value = { id = "R${seq}", body = "$variables.input.body", event = "$variables.input.event", at = "$now" } } },
        { exit = 1, stderr = "lost", append = { to = "reviews", value = { id = "R${seq}", body = "$variables.input.body" } } },
      },
      MyReviews = {
        stdout_state = { list = "reviews", template = { data = { node = { reviews = { nodes = "$list" } } } } },
        repeats = true,
      },
      Raw = { stdout_state = "reviews" },
    } })
    local submit = { query = "mutation SubmitReview($input: I!) { addPullRequestReview(input: $input) { x } }" }
    local timed_out = graphql(vim.tbl_extend("force", submit, { variables = { input = { body = "true", event = "APPROVE" } } }), 200)
    eq(124, timed_out.code)
    local lost = graphql(vim.tbl_extend("force", submit, { variables = { input = { body = "@/etc/hostname" } } }))
    eq(1, lost.code)
    local reviews = gh.list("reviews")
    eq(2, #reviews)
    eq({ "R1", "true", "APPROVE" }, { reviews[1].id, reviews[1].body, reviews[1].event })
    truthy(reviews[1].at:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$"), reviews[1].at)
    eq({ "R2", "@/etc/hostname" }, { reviews[2].id, reviews[2].body })
    local mine = vim.json.decode(graphql({ query = "query MyReviews { x }", variables = {} }).stdout)
    eq(reviews, mine.data.node.reviews.nodes)
    eq(reviews, vim.json.decode(graphql({ query = "query Raw { x }" }).stdout))
    eq(2, gh.count("SubmitReview"))
    eq(4, gh.server_state().seq, "one tick per call")
  end)

  it("keeps one queue across concurrent calls", function()
    local queue = {}
    for i = 1, 8 do
      queue[i] = { stdout = tostring(i) }
    end
    gh.scenario({ responses = { Q = queue } })
    local procs = {}
    for i = 1, 8 do
      procs[i] = system.run({ "gh", "api", "graphql", "--input", "-" }, { stdin = '{"query":"query Q { x }"}' })
    end
    local got = {}
    for i = 1, 8 do
      got[#got + 1] = tonumber(procs[i]:wait().stdout)
    end
    table.sort(got)
    eq({ 1, 2, 3, 4, 5, 6, 7, 8 }, got)
  end)

  it("answers auth status and repo view from the scenario, with defaults when absent", function()
    gh.scenario({ responses = {} })
    local auth = run_gh({ "auth", "status" })
    eq(0, auth.code)
    truthy(auth.stdout:find("Logged in", 1, true))
    eq({ parent = vim.NIL }, vim.json.decode(run_gh({ "repo", "view", "--json", "parent" }).stdout))
    gh.scenario({ responses = {
      ["auth status"] = { exit = 1, stderr = "You are not logged into any GitHub hosts.\n" },
      ["repo view"] = { stdout = { parent = { name = "lookout", owner = { login = "upstream" } } } },
      ["repos/o/r/pulls"] = { stdout = "[]" },
    } })
    eq(1, run_gh({ "auth", "status" }).code)
    eq("upstream", vim.json.decode(run_gh({ "repo", "view", "--json", "parent" }).stdout).parent.owner.login)
    eq("[]", run_gh({ "api", "repos/o/r/pulls" }).stdout)
    eq({ "auth status", "repo view", "repos/o/r/pulls" }, vim.tbl_map(function(c)
      return c.key
    end, gh.calls()))
  end)

  it("reads only newline-terminated log lines: a call still being appended counts once its line is complete", function()
    local paths = gh.scenario({ responses = {} })
    local complete = vim.json.encode({ argv = { "auth", "status" }, key = "auth status", at_ms = 1 })
    local appended = vim.json.encode({ argv = { "repo", "view" }, key = "repo view", at_ms = 2 })
    local fd = assert(io.open(paths.log, "wb"))
    fd:write(complete .. "\n" .. appended:sub(1, 20))
    fd:close()
    eq({ "auth status" }, vim.tbl_map(function(c)
      return c.key
    end, gh.calls()))
    eq(1, gh.count("auth status"))
    eq(0, gh.count("repo view"))

    fd = assert(io.open(paths.log, "ab"))
    fd:write(appended:sub(21) .. "\n")
    fd:close()
    eq(1, gh.count("repo view"))
    eq({ "auth status", "repo view" }, vim.tbl_map(function(c)
      return c.key
    end, gh.calls()))
  end)

  it("fails loudly without a scenario", function()
    gh.clear()
    local r = run_gh({ "auth", "status" })
    eq(1, r.code)
    truthy(r.stderr:find("LOOKOUT_FAKE_GH is not set", 1, true))
  end)
end)
