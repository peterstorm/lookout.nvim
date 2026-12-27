-- Harness self-test helper: runs tests/run.lua in a child Neovim over throwaway spec files and reads
-- its JUnit report back.

local M = {}

M.ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

---Writes spec files (name → Lua source) into a fresh temp dir; returns their absolute paths by name.
---@param specs table<string, string>
---@return table<string, string>
function M.write_specs(specs)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local paths = {}
  for name, source in pairs(specs) do
    local path = dir .. "/" .. name
    local fd = assert(io.open(path, "wb"))
    fd:write(source)
    fd:close()
    paths[name] = path
  end
  return paths
end

local function unescape(s)
  return (s:gsub("&#(%d+);", function(n)
    return string.char(tonumber(n))
  end):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&"))
end

local function attrs(tag)
  local out = {}
  for k, v in tag:gmatch('([%w_]+)="([^"]*)"') do
    out[k] = unescape(v)
  end
  return out
end

---@class lookout.test.JUnitCase
---@field classname string
---@field file string
---@field name string
---@field failure string?  the <failure> text
---@field error string?    the <error> text
---@field skipped string?  the <skipped/> message: a pending testcase's reason

---@class lookout.test.JUnit
---@field xml string
---@field root table               <testsuites> attributes
---@field suites table[]           <testsuite> attributes, in order
---@field cases lookout.test.JUnitCase[]

---A JUnit report of tests/run.lua's shape, parsed.
---@param xml string
---@return lookout.test.JUnit
function M.parse_junit(xml)
  local report = { xml = xml, root = attrs(xml:match("<testsuites([^>]*)>") or ""), suites = {}, cases = {} }
  for tag in xml:gmatch("<testsuite%s([^>]*)>") do
    report.suites[#report.suites + 1] = attrs(tag)
  end
  local pos = 1
  while true do
    local s, e, tag, selfclose = xml:find("<testcase%s([^>]-)(/?)>", pos)
    if not s then
      break
    end
    local case = attrs(tag)
    pos = e + 1
    if selfclose ~= "/" then
      local close = assert(xml:find("</testcase>", pos, true))
      local body = xml:sub(pos, close - 1)
      local kind, text = body:match("<(%a+)%s[^>]*>(.-)</%a+>")
      local skipped = body:match("<skipped%s([^>]-)/>")
      if kind then
        case[kind] = unescape(text)
      elseif skipped then
        case.skipped = attrs(skipped).message
      end
      pos = close + 1
    end
    report.cases[#report.cases + 1] = case
  end
  return report
end

---@class lookout.test.ChildRun
---@field code integer
---@field stdout string
---@field stderr string
---@field junit lookout.test.JUnit?

---Runs `nvim --headless -l tests/run.lua --junit <tmp> <args...>` from the repository root. The
---runner's own variables start at their defaults (the outer run's seed and counts do not leak in).
---@param args string[]
---@param env table<string, string>?
---@return lookout.test.ChildRun
function M.run(args, env)
  local report = vim.fn.tempname() .. "/report.xml"
  -- the Neovim running this spec, not whichever one PATH finds first
  local cmd = vim.list_extend({ vim.v.progpath, "--headless", "-l", M.ROOT .. "/tests/run.lua", "--junit", report }, args)
  env = vim.tbl_extend("force", { LOOKOUT_SEED = "", LOOKOUT_PROPERTY_RUNS = "", LOOKOUT_WAIT_MS = "" }, env or {})
  -- support.system: the child's whole stdout and stderr, on every Neovim (0.10's vim.system can drop them)
  local r = require("support.system").run(cmd, { cwd = M.ROOT, env = env }):wait(60000)
  local fd = io.open(report, "rb")
  local xml = fd and fd:read("*a")
  if fd then
    fd:close()
  end
  return { code = r.code, stdout = r.stdout or "", stderr = r.stderr or "", junit = xml and M.parse_junit(xml) or nil }
end

---The case with this name (first match), or nil.
---@param junit lookout.test.JUnit
---@param name string
---@return lookout.test.JUnitCase?
function M.case(junit, name)
  for _, c in ipairs(junit.cases) do
    if c.name == name then
      return c
    end
  end
  return nil
end

return M
