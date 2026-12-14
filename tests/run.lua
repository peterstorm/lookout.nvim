-- lookout's test runner (relay.nvim's, extended for Loom: AD-3, AD-9).
--
--   nvim -l tests/run.lua [--junit <path>] [--filter <text>] (--all | <spec files...>)
--
-- No dependencies. Specs are `*_spec.lua` files using the globals below:
--   describe(name, fn)  it(name, fn)  eq(expected, actual, msg?)  truthy(v, msg?)
--   fixture(name)  await(fn, ms?, what?)  property([n,] gen, prop)  after_each_check(fn) -> unregister
--   pending(reason)
--
-- `--all` runs every tests/**/*_spec.lua outside tests/deps and tests/support; with neither files nor
-- `--all` nothing runs (and `--junit` writes a zero-test report). `--junit` writes one <testsuite> per
-- spec file and one <testcase> per `it` (name = the it() name). A file that fails to load gets a
-- testcase named by its own path with <error>: name == classname == file is how Loom's JUnit reader
-- (classifyTestcase, ADR-0037) recognizes a collection error. This deviates from the plan's `(load)`
-- name, which Loom would read as an ordinary failed test. After every testcase the registered
-- after-each checks run; a failing check fails that testcase.
--
-- pending(reason), inside an `it`, ends that testcase as pending: a precondition the environment cannot
-- meet (running as root, a filesystem ignoring modes), never a defect of lookout's. It is no failure: the
-- report gives it <skipped message="reason"/>, stderr a `PENDING <file> › <name>: <reason>` line and the
-- summary its count. A testcase that fails after calling it (an assertion the body still ran, or an
-- after-each check) is failed, not pending.
--
-- Exit 0 when everything passed, 1 on any failure, 2 on a usage error. A run given spec files (or --all)
-- that verified nothing also exits 1: no testcase ran (a wrong working directory, a changed glob, a
-- --filter matching nothing), or every testcase that ran was pending. A green run always checked
-- something; a pending testcase beside one that passed leaves the run green.
--
-- Environment: LOOKOUT_SEED (property seed, default 20261211), LOOKOUT_PROPERTY_RUNS (cases per
-- property, default 100), LOOKOUT_WAIT_MS (await's default wait, default 1500).

-- Canonical temp paths: git answers resolved paths, and macOS's TMPDIR (/var/folders/...) is a symlink
-- (to /private/var/folders/...). Neovim makes its temp dir under TMPDIR on the first tempname(), which
-- nothing has called yet, so resolving TMPDIR here makes every tempname() a spec, a support module or a
-- child Neovim takes canonical.
if (vim.env.TMPDIR or "") ~= "" then
  vim.env.TMPDIR = vim.uv.fs_realpath(vim.env.TMPDIR) or vim.env.TMPDIR
end

local root = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
package.path = table.concat({ root .. "/lua/?.lua", root .. "/lua/?/init.lua", root .. "/tests/?.lua", package.path }, ";")
vim.opt.rtp:prepend(root)
vim.cmd("filetype on") -- `nvim -l` skips it; real editors have it

-- Hermetic: no plugins from this machine's data directory (site/, pack/). Optional plugins come only
-- from tests/deps through world.use_deps (AD-21), so a spec without use_deps sees none of them.
local data = vim.fn.stdpath("data") .. "/"
vim.opt.rtp = vim.tbl_filter(function(p)
  return p == root or not vim.startswith(p .. "/", data) -- keep this checkout wherever it lives
end, vim.opt.rtp:get())
vim.opt.packpath = {}

-- Pure: the command line and environment, parsed -----------------------------------------------------

---@alias lookout.test.Selection { kind: "all" } | { kind: "files", files: string[] } | { kind: "none" }
---@class lookout.test.Invocation
---@field junit string?
---@field filter string?
---@field selection lookout.test.Selection

---@param argv string[]
---@return lookout.test.Invocation? invocation
---@return string? usage_error
local function parse_args(argv)
  local junit, filter, all, files = nil, nil, false, {}
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "--all" then
      all = true
    elseif a == "--junit" or a == "--filter" then
      local v = argv[i + 1]
      if v == nil or v == "" then
        return nil, a .. " needs a value"
      end
      if (a == "--junit" and junit) or (a == "--filter" and filter) then
        return nil, a .. " given twice"
      end
      if a == "--junit" then
        junit = v
      else
        filter = v
      end
      i = i + 1
    elseif a:sub(1, 1) == "-" then
      return nil, "unknown option " .. a
    else
      files[#files + 1] = a
    end
    i = i + 1
  end
  if all and #files > 0 then
    return nil, "pass --all or spec files, not both"
  end
  local selection = all and { kind = "all" } or (#files > 0 and { kind = "files", files = files } or { kind = "none" })
  return { junit = junit, filter = filter, selection = selection }
end

---@param name string
---@param raw string?
---@param default integer
---@param min integer
---@return integer? value
---@return string? error
local function parse_count(name, raw, default, min)
  if raw == nil or raw == "" then
    return default
  end
  local n = tonumber(raw)
  if n == nil or n ~= math.floor(n) or n < min then
    return nil, ("%s must be an integer >= %d, got %q"):format(name, min, raw)
  end
  return n
end

local function usage(msg)
  io.stderr:write(
    ("run.lua: %s\nusage: nvim -l tests/run.lua [--junit <path>] [--filter <text>] (--all | <spec files...>)\n"):format(msg)
  )
  os.exit(2)
end

local args, arg_error = parse_args(vim.list_slice(_G.arg or {}, 1))
if not args then
  usage(arg_error)
end
local SEED, seed_error = parse_count("LOOKOUT_SEED", vim.env.LOOKOUT_SEED, 20261211, 0)
local RUNS, runs_error = parse_count("LOOKOUT_PROPERTY_RUNS", vim.env.LOOKOUT_PROPERTY_RUNS, 100, 1)
local WAIT_MS, wait_error = parse_count("LOOKOUT_WAIT_MS", vim.env.LOOKOUT_WAIT_MS, 1500, 1)
local env_error = seed_error or runs_error or wait_error
if env_error then
  usage(env_error)
end
---@cast args lookout.test.Invocation
---@cast SEED integer
---@cast RUNS integer
---@cast WAIT_MS integer

-- Pure: JUnit XML -----------------------------------------------------------------------------------

---Valid UTF-8 with no character XML 1.0 forbids: an error text may carry raw process output.
---@param s string
---@return string
local function xml_safe_text(s)
  local out, i, n = {}, 1, #s
  while i <= n do
    local c = s:byte(i)
    local len = c < 0x80 and 1 or (c >= 0xC2 and c <= 0xDF) and 2 or (c >= 0xE0 and c <= 0xEF) and 3 or (c >= 0xF0 and c <= 0xF4) and 4 or 0
    local ok = len > 0 and i + len - 1 <= n
    for k = 1, ok and len - 1 or 0 do
      local b = s:byte(i + k)
      ok = ok and b >= 0x80 and b <= 0xBF
    end
    if ok and len == 1 and (c < 0x20 and c ~= 0x09 and c ~= 0x0A and c ~= 0x0D) then
      ok = false
    end
    if ok then
      out[#out + 1] = s:sub(i, i + len - 1)
      i = i + len
    else
      out[#out + 1] = ("\\x%02x"):format(c)
      i = i + 1
    end
  end
  return table.concat(out)
end

local XML_ESCAPES = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }
local ATTR_ESCAPES = vim.tbl_extend("force", XML_ESCAPES, { ["\n"] = "&#10;", ["\r"] = "&#13;", ["\t"] = "&#9;" })

local function xml_text(s)
  return (xml_safe_text(s):gsub("[&<>\"']", XML_ESCAPES))
end

local function xml_attr(s)
  return (xml_safe_text(s):gsub("[&<>\"'\n\r\t]", ATTR_ESCAPES))
end

---@class lookout.test.Case
---@field name string
---@field seconds number
---@field outcome "passed" | "failed" | "load_error" | "pending"
---@field message string?  the failure, or the reason a pending testcase gave

---@class lookout.test.Suite
---@field file string  repo-relative path (absolute outside the checkout)
---@field seconds number
---@field cases lookout.test.Case[]

---The report of a run that ran nothing: zero counts in one empty suite. Loom's reader refuses a
---childless <testsuites/> as malformed; this parses as 0 tests. scripts/loom-test.ts writes the same text.
local EMPTY_REPORT = '<?xml version="1.0" encoding="UTF-8"?>\n'
  .. '<testsuites tests="0" failures="0" errors="0">'
  .. '<testsuite name="loom-test" tests="0" failures="0" errors="0" skipped="0"></testsuite>'
  .. "</testsuites>\n"

---@param suites lookout.test.Suite[]
---@return string
local function junit_xml(suites)
  if #suites == 0 then
    return EMPTY_REPORT
  end
  local head = '<?xml version="1.0" encoding="UTF-8"?>\n'
  local lines, total = {}, { tests = 0, failures = 0, errors = 0, skipped = 0, seconds = 0 }
  for _, suite in ipairs(suites) do
    local failures, errors, skipped = 0, 0, 0
    local body = {}
    for _, case in ipairs(suite.cases) do
      local open = ('    <testcase classname="%s" file="%s" name="%s" time="%.3f"'):format(
        xml_attr(suite.file),
        xml_attr(suite.file),
        xml_attr(case.name),
        case.seconds
      )
      if case.outcome == "passed" then
        body[#body + 1] = open .. "/>"
      elseif case.outcome == "pending" then
        skipped = skipped + 1
        body[#body + 1] = ('%s>\n      <skipped message="%s"/>\n    </testcase>'):format(open, xml_attr(case.message or ""))
      else
        local tag = case.outcome == "load_error" and "error" or "failure"
        if tag == "error" then
          errors = errors + 1
        else
          failures = failures + 1
        end
        local message = case.message or ""
        body[#body + 1] = ('%s>\n      <%s message="%s">%s</%s>\n    </testcase>'):format(
          open,
          tag,
          xml_attr(message:match("^[^\n]*")),
          xml_text(message),
          tag
        )
      end
    end
    lines[#lines + 1] = ('  <testsuite name="%s" file="%s" tests="%d" failures="%d" errors="%d" skipped="%d" time="%.3f">'):format(
      xml_attr(suite.file),
      xml_attr(suite.file),
      #suite.cases,
      failures,
      errors,
      skipped,
      suite.seconds
    )
    vim.list_extend(lines, body)
    lines[#lines + 1] = "  </testsuite>"
    total.tests = total.tests + #suite.cases
    total.failures = total.failures + failures
    total.errors = total.errors + errors
    total.skipped = total.skipped + skipped
    total.seconds = total.seconds + suite.seconds
  end
  return head
    .. ('<testsuites tests="%d" failures="%d" errors="%d" skipped="%d" time="%.3f">\n'):format(
      total.tests,
      total.failures,
      total.errors,
      total.skipped,
      total.seconds
    )
    .. table.concat(lines, "\n")
    .. "\n</testsuites>\n"
end

-- Pure: paths --------------------------------------------------------------------------------------

---@param abs string
---@return string
local function display_path(abs)
  return vim.startswith(abs, root .. "/") and abs:sub(#root + 2) or abs
end

---@param f string
---@return boolean
local function collectable(f)
  local rel = display_path(f)
  return vim.startswith(rel, "tests/") and not vim.startswith(rel, "tests/deps/") and not vim.startswith(rel, "tests/support/")
end

-- The spec globals ---------------------------------------------------------------------------------

local stack = {} ---@type string[]
local current ---@type lookout.test.Suite?
local checks = {} ---@type { fn: fun(ctx: table) }[]
local failures = {} ---@type string[]
local pendings = {} ---@type string[]
local passed, failed, pended = 0, 0, 0

---The running testcase's state: whether one runs, and the reason pending() gave in it (nil: none).
---@type { reason: string? }?
local running

---What pending() raises to end the body; `it` recognizes it by identity (debug.traceback hands a table
---error back unchanged).
local PENDING = {}

function _G.describe(name, fn)
  stack[#stack + 1] = name
  fn()
  stack[#stack] = nil -- an error escapes to the file's load-error testcase; the stack resets per file
end

---Registers a check run after every testcase from now on (process-wide); a check that raises fails
---that testcase. Returns a function that unregisters it.
---@param fn fun(ctx: { file: string, name: string, failed: boolean })
---@return fun()
function _G.after_each_check(fn)
  assert(type(fn) == "function", "after_each_check expects a function")
  local entry = { fn = fn }
  checks[#checks + 1] = entry
  return function()
    for i, c in ipairs(checks) do
      if c == entry then
        table.remove(checks, i)
        return
      end
    end
  end
end

function _G.it(name, fn)
  assert(current, "it() outside a spec file")
  local full = #stack > 0 and (table.concat(stack, " › ") .. " › " .. name) or name
  if args.filter and not full:find(args.filter, 1, true) then
    return
  end
  local t0 = vim.uv.hrtime()
  local case = { reason = nil } ---@type { reason: string? }
  running = case
  local ok, e = xpcall(fn, debug.traceback)
  running = nil
  local reason = case.reason
  -- pending() raised PENDING to end the body; a body that caught it and went on to fail is failed
  local message = not ok and e ~= PENDING and tostring(e) or nil
  local ctx = { file = current.file, name = name, failed = message ~= nil, pending = reason ~= nil and message == nil }
  for _, check in ipairs(vim.list_slice(checks, 1)) do
    local cok, ce = xpcall(check.fn, debug.traceback, ctx)
    if not cok then
      message = (message and (message .. "\n\n") or "") .. "after-each check failed: " .. tostring(ce)
    end
  end
  local seconds = (vim.uv.hrtime() - t0) / 1e9
  if message then
    current.cases[#current.cases + 1] = { name = name, seconds = seconds, outcome = "failed", message = message }
    failed = failed + 1
    failures[#failures + 1] = current.file .. " › " .. full .. "\n    " .. message:gsub("\n", "\n    ")
  elseif reason then
    current.cases[#current.cases + 1] = { name = name, seconds = seconds, outcome = "pending", message = reason }
    pended = pended + 1
    pendings[#pendings + 1] = ("PENDING %s › %s: %s"):format(current.file, full, reason)
  else
    current.cases[#current.cases + 1] = { name = name, seconds = seconds, outcome = "passed" }
    passed = passed + 1
  end
end

---Ends the running testcase as pending, naming why its precondition cannot hold here (see the header).
---Raises past the rest of the body; called outside a testcase, or without a reason, it is the spec's bug.
---@param reason string
function _G.pending(reason)
  if running == nil then
    error("pending() outside a testcase", 2)
  end
  if type(reason) ~= "string" or reason == "" then
    error("pending() needs the reason as a non-empty string", 2)
  end
  running.reason = reason
  error(PENDING, 0)
end

function _G.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%sexpected %s\n     got %s"):format(msg and (msg .. ": ") or "", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function _G.truthy(v, msg)
  if not v then
    error(msg or "expected a truthy value", 2)
  end
  return v
end

local fixture_text = {} ---@type table<string, string>
---A JSON file from tests/fixtures, decoded (a fresh table per call; the file is read once per run).
function _G.fixture(name)
  if not fixture_text[name] then
    local path = root .. "/tests/fixtures/" .. name
    local fd = assert(io.open(path, "rb"), "no fixture " .. path)
    fixture_text[name] = fd:read("*a")
    fd:close()
  end
  return vim.json.decode(fixture_text[name])
end

---Wait until fn() returns a value other than nil/false, or fail. `ms` defaults to LOOKOUT_WAIT_MS (1500).
function _G.await(fn, ms, what)
  local got
  vim.wait(ms or WAIT_MS, function()
    got = fn()
    return got ~= nil and got ~= false
  end, 10)
  if got == nil or got == false then
    error("timed out waiting for " .. (what or "a result"), 2)
  end
  return got
end

---Property check over generated inputs: `gen(rand)` builds one case, `prop(case)` asserts. Seeded from
---LOOKOUT_SEED at each call, so a failure reproduces; the failing case is printed. Without `n` it runs
---LOOKOUT_PROPERTY_RUNS cases; an explicit `n` is the count at the default of 100 and scales with it
---(`ceil(n * runs / 100)`, at least 1), so CI's 300 triples every property.
---@overload fun(gen: fun(rand: fun(m?: integer, n?: integer): number): any, prop: fun(case: any))
function _G.property(n, gen, prop)
  if type(n) == "function" then
    n, gen, prop = nil, n, gen
  end
  local runs = n and math.max(1, math.ceil(n * RUNS / 100)) or RUNS
  math.randomseed(SEED)
  for i = 1, runs do
    local case = gen(math.random)
    local ok, e = pcall(prop, case)
    if not ok then
      error(("property failed on case %d of %d (seed %d): %s\n    case: %s"):format(i, runs, SEED, e, vim.inspect(case)), 2)
    end
  end
end

-- Shell: collect, run, report ----------------------------------------------------------------------

local specs ---@type string[]
if args.selection.kind == "all" then
  specs = vim.tbl_filter(collectable, vim.fn.globpath(root .. "/tests", "**/*_spec.lua", false, true))
  specs = vim.tbl_map(vim.fs.normalize, specs)
elseif args.selection.kind == "files" then
  specs = vim.tbl_map(function(f)
    return vim.fs.normalize(vim.fn.fnamemodify(f, ":p"))
  end, args.selection.files)
else
  specs = {}
  io.stderr:write("run.lua: no spec files given (pass paths or --all); nothing ran\n")
end
table.sort(specs)

local suites = {} ---@type lookout.test.Suite[]
for _, spec in ipairs(specs) do
  current = { file = display_path(spec), seconds = 0, cases = {} }
  stack = {}
  local t0 = vim.uv.hrtime()
  local ok, e = xpcall(dofile, debug.traceback, spec)
  if not ok then
    failed = failed + 1
    -- named by its file, so Loom reads it as a collection error (see the header)
    current.cases[#current.cases + 1] = { name = current.file, seconds = 0, outcome = "load_error", message = tostring(e) }
    failures[#failures + 1] = current.file .. " (load)\n    " .. tostring(e):gsub("\n", "\n    ")
  end
  current.seconds = (vim.uv.hrtime() - t0) / 1e9
  suites[#suites + 1] = current
end

if args.junit then
  local path = vim.fn.fnamemodify(args.junit, ":p")
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"), "cannot write " .. path)
  fd:write(junit_xml(suites))
  fd:close()
end

for _, p in ipairs(pendings) do
  io.stderr:write(p .. "\n")
end
for _, f in ipairs(failures) do
  io.stderr:write("FAIL " .. f .. "\n\n")
end
if failed > 0 then
  io.stderr:write(("(LOOKOUT_SEED=%d)\n"):format(SEED))
end
-- Asked to run specs (files or --all) and nothing was verified: no testcase ran (a wrong working
-- directory, a changed glob or a --filter that matches nothing), or every one that ran was pending.
-- Plain CI has only the exit code, so this fails instead of reading green.
local verified_nothing = args.selection.kind ~= "none" and passed + failed == 0
if verified_nothing then
  local filter = args.filter and (" (--filter " .. args.filter .. ")") or ""
  if pended > 0 then
    io.stderr:write(("run.lua: every testcase that ran was pending (%d)%s: nothing was verified\n"):format(pended, filter))
  else
    io.stderr:write(("run.lua: %d spec file(s) given and no testcase ran%s\n"):format(#specs, filter))
  end
end
io.stdout:write(("%d passed, %d failed, %d pending\n"):format(passed, failed, pended))
os.exit((failed == 0 and not verified_nothing) and 0 or 1)
