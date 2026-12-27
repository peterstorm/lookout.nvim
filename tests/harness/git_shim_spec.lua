-- The git shim (tests/support/bin/git): logging, delays, passthrough.
local world = require("support.world")
local repo = require("support.repo")
local system = require("support.system")

---Runs the git on PATH (the shim) through support.system: its output read whole on every Neovim, and
---past `opts.timeout` SIGTERM, as vim.system's timeout sends.
local function run_git(args, opts)
  opts = opts or {}
  local t0 = vim.uv.hrtime()
  local r = system.run(vim.list_extend({ "git" }, args), { cwd = opts.cwd, stdin = opts.stdin, timeout = opts.timeout }):wait()
  return r, (vim.uv.hrtime() - t0) / 1e6
end

describe("git shim", function()
  it("is the git on PATH, with the real git in LOOKOUT_REAL_GIT", function()
    eq(world.BIN .. "/git", vim.fn.exepath("git"))
    truthy(vim.env.LOOKOUT_REAL_GIT ~= "" and vim.env.LOOKOUT_REAL_GIT ~= world.BIN .. "/git")
    eq(1, vim.fn.executable(vim.env.LOOKOUT_REAL_GIT))
  end)

  it("logs each call's argv, subcommand, cwd, start and end times and exit code", function()
    local r = repo.new()
    world.git_log()
    local ok = run_git({ "-C", r.dir, "-c", "core.quotePath=false", "rev-parse", "HEAD" })
    eq(r:rev("HEAD") .. "\n", ok.stdout)
    local bad = run_git({ "rev-parse", "--verify", "nope" }, { cwd = r.dir })
    eq(128, bad.code)
    local calls = world.git_calls()
    eq(2, #calls)
    eq({ "-C", r.dir, "-c", "core.quotePath=false", "rev-parse", "HEAD" }, calls[1].argv)
    eq({ "rev-parse", 0 }, { calls[1].sub, calls[1].exit })
    eq({ "rev-parse", "--verify", "nope" }, calls[2].argv)
    eq(128, calls[2].exit)
    eq(vim.uv.fs_realpath(r.dir), vim.uv.fs_realpath(calls[2].cwd), "the shim logs git's working directory")
    for _, c in ipairs(calls) do
      truthy(c.end_ms >= c.start_ms and math.abs(c.start_ms - os.time() * 1000) < 60000, vim.inspect(c))
    end
    eq(2, #world.git_calls("rev-parse"))
    eq(0, #world.git_calls("fetch"))
  end)

  it("world.git_calls reads whole lines only: a line a shim is still writing waits for the next read", function()
    local path = world.git_log()
    local line = '{"argv":["status"],"sub":"status","cwd":"/x","start_ms":1,"end_ms":2,"exit":0}\n'
    local fd = assert(io.open(path, "ab"))
    fd:write(line, line:sub(1, 30))
    fd:close()
    eq(1, #world.git_calls(), "the partial second line is not read yet")
    fd = assert(io.open(path, "ab"))
    fd:write(line:sub(31))
    fd:close()
    eq(2, #world.git_calls("status"))
  end)

  it("escapes argv into valid JSON", function()
    world.git_log()
    run_git({ "version", 'quo"te', "back\\slash", "new\nline", "tab\tand\1ctl", "ünïcode" })
    eq({ "version", 'quo"te', "back\\slash", "new\nline", "tab\tand\1ctl", "ünïcode" }, world.git_calls()[1].argv)
  end)

  it("passes stdin, stdout and exit codes through", function()
    local r = repo.new()
    world.git_log()
    local hashed = run_git({ "hash-object", "--stdin" }, { cwd = r.dir, stdin = "hello\n" })
    eq("ce013625030ba8dba906f756967f9e9ca394464a\n", hashed.stdout)
    world.slow_git({ ["hash-object"] = 50 })
    eq(hashed.stdout, run_git({ "hash-object", "--stdin" }, { cwd = r.dir, stdin = "hello\n" }).stdout, "stdin survives a delay")
  end)

  it("delays only the named subcommands (LOOKOUT_SLOW_GIT)", function()
    local r = repo.new()
    world.git_log()
    world.slow_git({ status = 300, fetch = 1500 })
    eq("fetch:1500,status:300", vim.env.LOOKOUT_SLOW_GIT)
    local _, slow = run_git({ "-C", r.dir, "status", "--porcelain" })
    local _, fast = run_git({ "-C", r.dir, "rev-parse", "HEAD" })
    truthy(slow >= 300, ("status took %.0f ms"):format(slow))
    local status = world.git_calls("status")[1]
    truthy(status.end_ms - status.start_ms >= 300, vim.inspect(status))
    -- undelayed: the shim's own log says rev-parse took less than the 300 ms status was held for (a
    -- wall-clock ceiling on the outer call would measure only the machine's load)
    local rev_parse = world.git_calls("rev-parse")[1]
    truthy(rev_parse.end_ms - rev_parse.start_ms < 300, vim.inspect(rev_parse))
    truthy(fast < slow, ("rev-parse took %.0f ms, status %.0f ms"):format(fast, slow))
  end)

  it("refuses a malformed LOOKOUT_SLOW_GIT entry with exit 2, naming it, before running git", function()
    local r = repo.new()
    world.git_log()
    for _, case in ipairs({
      { setting = "fetch:abc", entry = "fetch:abc" },
      { setting = "status:", entry = "status:" },
      { setting = "status:300,fetch:-1", entry = "fetch:-1" },
    }) do
      vim.env.LOOKOUT_SLOW_GIT = case.setting
      local res = run_git({ "-C", r.dir, "status", "--porcelain" })
      eq(2, res.code, case.setting)
      truthy(res.stderr:find(("git shim: bad LOOKOUT_SLOW_GIT entry '%s' (want name:ms)"):format(case.entry), 1, true), res.stderr)
      eq("", res.stdout, "git did not run")
    end
    world.slow_git(nil)
    eq(0, #world.git_calls(), "a refused call is not logged as a git call")
  end)

  it("ends at once when stopped during a delay, logging the signal", function()
    local r = repo.new()
    world.git_log()
    world.slow_git({ fetch = 1500 })
    local res, ms = run_git({ "fetch", "origin" }, { cwd = r.dir, timeout = 200 })
    eq(124, res.code)
    truthy(ms < 1500, ("stopped after %.0f ms, before the 1500 ms delay ran out"):format(ms))
    local fetch = world.git_calls("fetch")[1]
    eq({ 143, "TERM" }, { fetch.exit, fetch.signal })
  end)

  it("execs git directly with neither a log nor delays", function()
    local r = repo.new()
    eq(nil, vim.env.LOOKOUT_FAKE_GIT_LOG)
    eq(nil, vim.env.LOOKOUT_SLOW_GIT)
    eq(r:rev("HEAD") .. "\n", run_git({ "rev-parse", "HEAD" }, { cwd = r.dir }).stdout)
  end)

  it("refuses to run without LOOKOUT_REAL_GIT", function()
    local res = system.run({ world.BIN .. "/git", "version" }, { env = { LOOKOUT_REAL_GIT = "" } }):wait()
    eq(127, res.code)
    truthy(res.stderr:find("LOOKOUT_REAL_GIT is not set", 1, true))
  end)
end)
