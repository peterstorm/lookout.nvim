-- tests/run.lua: JUnit shape, load errors, filter, after-each checks, exit codes, properties.
local child = require("harness.child")

local SPECS = {
  ["mixed_spec.lua"] = [[
describe("outer", function()
  it("passes", function() eq(1, 1) end)
  describe("inner", function()
    it("fails & <escapes> \"quotes\"", function() eq({ a = 1 }, { a = 2 }, "tables") end)
  end)
end)
it("top-level passes", function() truthy(true) end)
]],
  ["broken_spec.lua"] = [[
it("runs before the break", function() end)
error("boom at load")
]],
  ["control_spec.lua"] = [[
it("an error with control bytes", function() error("bad \1\2 byte \255 end") end)
]],
}

describe("runner", function()
  it("writes one testsuite per file and one testcase per it, named by the it() name", function()
    local paths = child.write_specs(SPECS)
    local run = child.run({ paths["mixed_spec.lua"] })
    eq(1, run.code, "exit code")
    truthy(run.stdout:find("2 passed, 1 failed", 1, true), run.stdout)
    local junit = assert(run.junit)
    eq(1, #junit.suites)
    eq(paths["mixed_spec.lua"], junit.suites[1].name)
    eq(paths["mixed_spec.lua"], junit.suites[1].file)
    eq({ "3", "1", "0" }, { junit.suites[1].tests, junit.suites[1].failures, junit.suites[1].errors })
    eq({ "3", "1", "0" }, { junit.root.tests, junit.root.failures, junit.root.errors })
    eq({ "passes", 'fails & <escapes> "quotes"', "top-level passes" }, vim.tbl_map(function(c)
      return c.name
    end, junit.cases))
    for _, c in ipairs(junit.cases) do
      eq(paths["mixed_spec.lua"], c.classname)
      eq(paths["mixed_spec.lua"], c.file)
    end
    local failure = assert(child.case(junit, 'fails & <escapes> "quotes"')).failure
    truthy(failure and failure:find("tables: expected", 1, true), failure)
    eq(nil, child.case(junit, "passes").failure)
  end)

  it("names files inside the checkout by their repository-relative path", function()
    local run = child.run({ "tests/harness/fixtures/pass_spec.lua" })
    eq(0, run.code, run.stderr)
    local junit = assert(run.junit)
    eq("tests/harness/fixtures/pass_spec.lua", junit.suites[1].name)
    eq("tests/harness/fixtures/pass_spec.lua", junit.cases[1].classname)
    eq("tests/harness/fixtures/pass_spec.lua", junit.cases[1].file)
  end)

  it("reports a file that fails to load as a testcase named by its path (Loom's collection error), keeping the cases that ran", function()
    local paths = child.write_specs(SPECS)
    local run = child.run({ paths["broken_spec.lua"], paths["mixed_spec.lua"] })
    eq(1, run.code)
    local junit = assert(run.junit)
    eq(2, #junit.suites)
    local load = assert(child.case(junit, paths["broken_spec.lua"]))
    truthy(load.error and load.error:find("boom at load", 1, true), vim.inspect(load))
    eq(nil, load.failure)
    eq({ paths["broken_spec.lua"], paths["broken_spec.lua"] }, { load.classname, load.file }, "name == classname == file")
    eq(nil, child.case(junit, "(load)"))
    truthy(child.case(junit, "runs before the break"))
    local broken = junit.suites[1].name == paths["broken_spec.lua"] and junit.suites[1] or junit.suites[2]
    eq({ "2", "0", "1" }, { broken.tests, broken.failures, broken.errors })
  end)

  it("reports a missing file as a load error named by its repository-relative path", function()
    local run = child.run({ "tests/harness/fixtures/no_such_spec.lua" })
    eq(1, run.code)
    local load = assert(child.case(assert(run.junit), "tests/harness/fixtures/no_such_spec.lua"))
    truthy(load.error)
    eq("tests/harness/fixtures/no_such_spec.lua", load.classname)
  end)

  it("keeps the report valid UTF-8 XML when an error carries control bytes", function()
    local paths = child.write_specs(SPECS)
    local run = child.run({ paths["control_spec.lua"] })
    eq(1, run.code)
    local xml = assert(run.junit).xml
    eq(nil, xml:find("[%z\1-\8\11\12\14-\31]"), "no control characters")
    truthy(vim.str_utfindex(xml, "utf-8") ~= nil)
    truthy(xml:find("bad \\x01\\x02 byte \\xff end", 1, true), xml)
  end)

  it("runs only the testcases whose full name contains --filter", function()
    local paths = child.write_specs(SPECS)
    local run = child.run({ "--filter", "outer › inner", paths["mixed_spec.lua"] })
    eq(1, run.code)
    eq({ 'fails & <escapes> "quotes"' }, vim.tbl_map(function(c)
      return c.name
    end, assert(run.junit).cases))
    local pass = child.run({ "--filter", "top-level", paths["mixed_spec.lua"] })
    eq(0, pass.code)
    eq(1, #assert(pass.junit).cases)
  end)

  it("runs nothing and writes a zero-test report with neither files nor --all", function()
    local run = child.run({})
    eq(0, run.code)
    truthy(run.stdout:find("0 passed, 0 failed", 1, true))
    -- the same text as scripts/loom-test.ts's EMPTY_REPORT (its test pins this literal too)
    eq(
      '<?xml version="1.0" encoding="UTF-8"?>\n<testsuites tests="0" failures="0" errors="0">'
        .. '<testsuite name="loom-test" tests="0" failures="0" errors="0" skipped="0"></testsuite></testsuites>\n',
      assert(run.junit).xml
    )
  end)

  it("refuses usage errors with exit 2", function()
    eq(2, child.run({ "--all", "tests/harness/fixtures/pass_spec.lua" }).code)
    eq(2, child.run({ "--bogus" }).code)
    eq(2, child.run({ "--filter" }).code)
    eq(2, child.run({}, { LOOKOUT_SEED = "abc" }).code)
    eq(2, child.run({}, { LOOKOUT_PROPERTY_RUNS = "0" }).code)
  end)

  it("fails a testcase whose registered after-each check raises, and runs checks after failures too", function()
    local paths = child.write_specs({
      ["checks_spec.lua"] = [[
local seen = {}
local unregister = after_each_check(function(ctx)
  seen[#seen + 1] = ctx.name .. (ctx.failed and ":failed" or ":passed")
  if ctx.name == "poisoned" then error("check says no") end
end)
it("clean", function() end)
it("poisoned", function() end)
it("already failing", function() error("own failure") end)
it("saw every case", function()
  eq({ "clean:passed", "poisoned:passed", "already failing:failed" }, seen)
end)
it("after unregistering", function() unregister() end) -- takes effect for this case already
it("not checked", function() eq(4, #seen) end)
]],
    })
    local run = child.run({ paths["checks_spec.lua"] })
    local junit = assert(run.junit)
    eq(nil, child.case(junit, "clean").failure)
    truthy(child.case(junit, "poisoned").failure:find("after%-each check failed: .*check says no"))
    local both = child.case(junit, "already failing").failure
    truthy(both:find("own failure", 1, true) and not both:find("after-each", 1, true), both)
    eq(nil, child.case(junit, "saw every case").failure)
    eq(nil, child.case(junit, "not checked").failure, child.case(junit, "not checked").failure)
  end)

  it("--all collects tests/**/*_spec.lua outside tests/deps and tests/support", function()
    local run = child.run({ "--all", "--filter", "fixture passes" })
    eq(0, run.code, run.stderr)
    local files = {}
    for _, s in ipairs(assert(run.junit).suites) do
      files[#files + 1] = s.file
      truthy(vim.startswith(s.file, "tests/"), s.file)
      truthy(not vim.startswith(s.file, "tests/deps/") and not vim.startswith(s.file, "tests/support/"), s.file)
    end
    truthy(vim.tbl_contains(files, "tests/harness/runner_spec.lua"))
    truthy(vim.tbl_contains(files, "tests/harness/fixtures/pass_spec.lua"))
    eq(files, vim.fn.sort(vim.deepcopy(files)))
  end)

  it("seeds properties from LOOKOUT_SEED and scales case counts by LOOKOUT_PROPERTY_RUNS", function()
    local paths = child.write_specs({
      ["prop_spec.lua"] = [[
local counts, firsts = {}, {}
it("default count", function()
  local n = 0
  property(function(r) return r(1, 1e6) end, function(x) n = n + 1; firsts[#firsts + 1] = n == 1 and x or nil end)
  counts.default = n
end)
it("explicit count", function()
  local n = 0
  property(20, function(r) return r(1, 1e6) end, function() n = n + 1 end)
  counts.explicit = n
end)
it("report", function() error("COUNTS " .. counts.default .. " " .. counts.explicit .. " FIRST " .. firsts[1]) end)
it("shrinks to the failing case", function()
  property(function(r) return r(1, 10) end, function(x) assert(x < 0, "never") end)
end)
]],
    })
    local function report(env)
      local junit = assert(child.run({ paths["prop_spec.lua"] }, env).junit)
      local d, e, first = child.case(junit, "report").failure:match("COUNTS (%d+) (%d+) FIRST (%d+)")
      return tonumber(d), tonumber(e), first, child.case(junit, "shrinks to the failing case").failure
    end
    local d, e, first, failing = report(nil)
    eq({ 100, 20 }, { d, e })
    truthy(failing:find("property failed on case 1 of 100 %(seed 20261211%)"), failing)
    local d3, e3, first3 = report({ LOOKOUT_PROPERTY_RUNS = "300" })
    eq({ 300, 60 }, { d3, e3 })
    eq(first, first3, "same seed, same first case")
    local _, _, other = report({ LOOKOUT_SEED = "7" })
    truthy(other ~= first, "another seed, another case")
  end)

  it("await answers the value or fails naming what it waited for", function()
    eq(3, await(function()
      return 3
    end))
    local ok, e = pcall(await, function()
      return false
    end, 20, "the thing")
    eq(false, ok)
    truthy(tostring(e):find("timed out waiting for the thing", 1, true))
  end)
end)
