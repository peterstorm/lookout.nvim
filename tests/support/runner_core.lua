-- The pure half of tests/run.lua: the command line and environment parsed, the JUnit report built, the
-- spec paths classified. No I/O, no exit, no global: tests/run.lua is the shell that reads argv and the
-- environment, runs the specs and exits, and tests/harness/runner_core_spec.lua checks this half
-- directly, without spawning a child Neovim. The report shape is Loom's JUnit contract (ADR-0037), and
-- scripts/loom-test.ts writes the same EMPTY_REPORT text.

local M = {}

---@alias lookout.test.Selection { kind: "all" } | { kind: "files", files: string[] } | { kind: "none" }
---@class lookout.test.Invocation
---@field junit string?
---@field filter string?
---@field selection lookout.test.Selection

---@param argv string[]
---@return lookout.test.Invocation? invocation
---@return string? usage_error
function M.parse_args(argv)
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

---An integer environment setting: `default` when unset or empty, an error naming it otherwise.
---@param name string
---@param raw string?
---@param default integer
---@param min integer
---@return integer? value
---@return string? error
function M.parse_count(name, raw, default, min)
  if raw == nil or raw == "" then
    return default
  end
  local n = tonumber(raw)
  if n == nil or n ~= math.floor(n) or n < min then
    return nil, ("%s must be an integer >= %d, got %q"):format(name, min, raw)
  end
  return n
end

-- JUnit XML ------------------------------------------------------------------------------------------

---The allowed range of a multi-byte sequence's second byte, by lead byte (RFC 3629 table 3-7): it rules
---out overlong forms (E0, F0), UTF-16 surrogates (ED) and code points past U+10FFFF (F4).
---@param lead integer
---@return integer lo
---@return integer hi
local function second_byte_range(lead)
  if lead == 0xE0 then
    return 0xA0, 0xBF
  elseif lead == 0xED then
    return 0x80, 0x9F
  elseif lead == 0xF0 then
    return 0x90, 0xBF
  elseif lead == 0xF4 then
    return 0x80, 0x8F
  end
  return 0x80, 0xBF
end

---The byte length of the sequence a lead byte opens, or 0 for a byte no sequence starts with.
---@param c integer
---@return integer
local function sequence_length(c)
  if c < 0x80 then
    return 1
  elseif c >= 0xC2 and c <= 0xDF then
    return 2
  elseif c >= 0xE0 and c <= 0xEF then
    return 3
  elseif c >= 0xF0 and c <= 0xF4 then
    return 4
  end
  return 0
end

---Whether the `len` bytes at `i` are one character XML 1.0 allows (#x9 | #xA | #xD | [#x20-#xD7FF] |
---[#xE000-#xFFFD] | [#x10000-#x10FFFF]), in shortest-form UTF-8.
---@param s string
---@param i integer
---@param len integer
---@return boolean
local function allowed_char(s, i, len)
  local c = s:byte(i)
  if len == 0 or i + len - 1 > #s then
    return false
  end
  if len == 1 then
    return c >= 0x20 or c == 0x09 or c == 0x0A or c == 0x0D
  end
  for k = 1, len - 1 do
    local b = s:byte(i + k)
    local lo, hi = 0x80, 0xBF
    if k == 1 then
      lo, hi = second_byte_range(c)
    end
    if b < lo or b > hi then
      return false
    end
  end
  -- U+FFFE and U+FFFF (EF BF BE, EF BF BF) are noncharacters XML 1.0 excludes
  return not (len == 3 and c == 0xEF and s:byte(i + 1) == 0xBF and s:byte(i + 2) >= 0xBE)
end

---Valid UTF-8 with no character XML 1.0 forbids: an error text may carry raw process output. Each byte
---that does not start an allowed character is written as `\xNN`, and the scan resumes at the next byte.
---@param s string
---@return string
function M.xml_safe_text(s)
  local out, i, n = {}, 1, #s
  while i <= n do
    local c = s:byte(i)
    local len = sequence_length(c)
    if allowed_char(s, i, len) then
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
  return (M.xml_safe_text(s):gsub("[&<>\"']", XML_ESCAPES))
end

local function xml_attr(s)
  return (M.xml_safe_text(s):gsub("[&<>\"'\n\r\t]", ATTR_ESCAPES))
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
M.EMPTY_REPORT = '<?xml version="1.0" encoding="UTF-8"?>\n'
  .. '<testsuites tests="0" failures="0" errors="0">'
  .. '<testsuite name="loom-test" tests="0" failures="0" errors="0" skipped="0"></testsuite>'
  .. "</testsuites>\n"

---@param suites lookout.test.Suite[]
---@return string
function M.junit_xml(suites)
  if #suites == 0 then
    return M.EMPTY_REPORT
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
        local tag ---@type "error" | "failure"
        if case.outcome == "load_error" then
          tag, errors = "error", errors + 1
        else
          tag, failures = "failure", failures + 1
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

-- Paths ---------------------------------------------------------------------------------------------

---`abs` relative to the checkout `root`, or `abs` itself outside it.
---@param root string
---@param abs string
---@return string
function M.display_path(root, abs)
  return vim.startswith(abs, root .. "/") and abs:sub(#root + 2) or abs
end

---Whether `--all` collects the spec at repo-relative `rel`: under tests/, outside tests/deps and
---tests/support.
---@param rel string
---@return boolean
function M.collectable(rel)
  return vim.startswith(rel, "tests/") and not vim.startswith(rel, "tests/deps/") and not vim.startswith(rel, "tests/support/")
end

return M
