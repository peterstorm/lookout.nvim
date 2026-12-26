-- The deepen-placement-async refactor's structural scans.
--
-- SC-007 (FR-012, AS-013): the retired name of Item drift is gone from code, tests and user docs. This
-- scan, and the one for the placement names core/placement.lua replaced, read raw text, comments included,
-- and build each retired name by concatenation, so this file never matches itself. CONTEXT.md and docs/adr/
-- are outside SC-007's scan: CONTEXT.md names the retired term once, on Item drift's _Avoid_ line, which has
-- its own testcase, and the ADRs are historical text.
--
-- AS-014: every lookout type an annotation names is declared.
--
-- SC-010's scan reads through tests/architecture/source.lua's tokenizer, so comments and string contents
-- never count there.
--
-- SC-010 (FR-036, AD-6): no trial transition of LC-1 in the orchestrator. An LC-1 step is the answer of
-- `submit_machine.transition(` or `submit_machine.unmatched(`, and the orchestrator branches only on a
-- step it took and kept: each call's result is bound to a local, `local s = submit_machine.<step>(...)`,
-- and never read through the call (`(...).ok`), which is also what a call inside an `if` or `elseif`
-- condition is. The machine is followed under every local name its require is bound to, and an alias
-- (a step function named without being called, the module used as a value, its require bound any other way,
-- or its name given to anything but a direct require, as in `pcall(require, "...")`) is flagged too, since
-- its calls would escape the scan. v1's `comments.lua` probed with
-- `transition(state, { kind = "replaced" }).ok` to learn where `unmatched` had gone; the unmatched step now
-- names its next action, so no probe is needed.
-- The scan is not vacuous: comments.lua must still call both step functions and read a step's `.next`.

local source = require("architecture.source")

local MACHINE = "lookout.core.submit_machine"

---The LC-1 step functions a call of which must be bound to a local.
local STEP_FUNCTIONS = { transition = true, unmatched = true }

---@param tok arch.Token?
---@param type string
---@param value string?
---@return boolean
local function is(tok, type, value)
  return tok ~= nil and tok.type == type and (value == nil or tok.value == value)
end

---The index of the `)` closing the `(` at tokens[open], or nil when it never closes.
---@param tokens arch.Token[]
---@param open integer
---@return integer?
local function closing(tokens, open)
  local depth = 0
  for k = open, #tokens do
    if is(tokens[k], "op", "(") then
      depth = depth + 1
    elseif is(tokens[k], "op", ")") then
      depth = depth - 1
      if depth == 0 then
        return k
      end
    end
  end
  return nil
end

---@class refactor.Steps
---@field unbound { line: integer, call: string }[]  LC-1 step calls (or aliases) not bound to a local
---@field calls table<string, integer>               step function name -> its calls
---@field next_reads integer                         reads of a `.next` field

---True when tokens[k] is a name read as a variable: not a field after `.` or a method after `:`.
---@param tokens arch.Token[]
---@param k integer
---@return boolean
local function free(tokens, k)
  return is(tokens[k], "name") and not (is(tokens[k - 1], "op", ".") or is(tokens[k - 1], "op", ":"))
end

---The index of the last token of `require "<MACHINE>"` or `require("<MACHINE>")` beginning at tokens[k],
---or nil when none begins there.
---@param tokens arch.Token[]
---@param k integer
---@return integer?
local function machine_require(tokens, k)
  if not (free(tokens, k) and tokens[k].value == "require") then
    return nil
  elseif is(tokens[k + 1], "string", MACHINE) then
    return k + 1
  elseif is(tokens[k + 1], "op", "(") and is(tokens[k + 2], "string", MACHINE) and is(tokens[k + 3], "op", ")") then
    return k + 3
  end
  return nil
end

---True when `tok`, just after an expression, reads something off it: a field, a method, an index or a call.
---@param tok arch.Token?
---@return boolean
local function reads_off(tok)
  return is(tok, "op", ".") or is(tok, "op", ":") or is(tok, "op", "[") or is(tok, "op", "(")
end

---True when tokens[k] is the `<value>` of `local <name> = <value>`.
---@param tokens arch.Token[]
---@param k integer
---@return boolean
local function bound_to_local(tokens, k)
  return is(tokens[k - 1], "op", "=") and is(tokens[k - 2], "name") and is(tokens[k - 3], "name", "local")
end

---SC-010 over one source. The machine is reached through the names its require is bound to,
---`local <name> = require(MACHINE)`, under any spelling; a require of it bound any other way, its module
---name outside a direct require (`pcall(require, MACHINE)`), or a name of it used as a value (an alias), is
---flagged, since what it reaches would escape the scan. Through those names, every `<name>.transition` or
---`<name>.unmatched` reference that is not `local <x> = <name>.<step>(...)` with nothing read off the call
---is flagged. Also counts what the source calls and its `.next` reads.
---@param src string
---@return refactor.Steps
local function lc1_steps(src)
  local tokens = source.tokenize(src)
  local found = { unbound = {}, calls = { transition = 0, unmatched = 0 }, next_reads = 0 }
  local function flag(line, call)
    found.unbound[#found.unbound + 1] = { line = line, call = call }
  end
  local names, declared = {}, {} -- the machine's local names; the token index of each declaration
  local required = 0 -- the last token of the latest direct require
  for k, tok in ipairs(tokens) do
    local last = machine_require(tokens, k)
    if last then
      required = last
      if bound_to_local(tokens, k) and not reads_off(tokens[last + 1]) then
        names[tokens[k - 2].value], declared[k - 2] = true, true
      else
        flag(tok.line, ('require("%s")'):format(MACHINE))
      end
    elseif is(tok, "string", MACHINE) and k > required then
      flag(tok.line, ('"%s" outside a direct require'):format(MACHINE))
    end
  end
  for k, tok in ipairs(tokens) do
    local field = tokens[k + 2]
    if free(tokens, k) and names[tok.value] and not declared[k] then
      if not (is(tokens[k + 1], "op", ".") and is(field, "name")) then
        flag(tok.line, tok.value) -- the module as a value
      elseif STEP_FUNCTIONS[field.value] then
        local close = is(tokens[k + 3], "op", "(") and closing(tokens, k + 3)
        if close then
          found.calls[field.value] = found.calls[field.value] + 1
        end
        if not (close and bound_to_local(tokens, k) and not reads_off(tokens[close + 1])) then
          flag(tok.line, tok.value .. "." .. field.value)
        end
      end
    end
  end
  for _, c in ipairs(source.chains(tokens)) do
    if c.chain:match("%.next$") then
      found.next_reads = found.next_reads + 1
    end
  end
  table.sort(found.unbound, function(a, b)
    return a.line < b.line
  end)
  return found
end

---@param steps refactor.Steps
---@return integer[]
local function lines(steps)
  return vim.tbl_map(function(u)
    return u.line
  end, steps.unbound)
end

describe("SC-010: no trial transition of LC-1 in the orchestrator", function()
  it("flags v1's probe, and a step read through its call in a condition, a binding or an alias", function()
    local probe = table.concat({
      'local submit_machine = require("lookout.core.submit_machine")',
      "local function reconcile(t, queried_at)",
      '  step(t, { kind = "unmatched", queried_at = queried_at })',
      '  if submit_machine.transition(t.submission.state, { kind = "replaced" }).ok then -- the step entered replacing',
      "    return replace(t)",
      "  end",
      '  if x then elseif submit_machine.unmatched(t.submission.state, queried_at).next == "replace" then end',
      "  local ok = submit_machine.transition(t.submission.state, { kind = \"send\" }).ok",
      "  local probe = submit_machine.transition",
      "  return submit_machine.unmatched(t.submission.state, queried_at)",
      "end",
    }, "\n")
    local got = lc1_steps(probe)
    eq({ 4, 7, 8, 9, 10 }, lines(got))
    eq("submit_machine.transition", got.unbound[1].call)
  end)

  it("flags the machine reached under another name: a renamed require's probe, a require read through, and the module passed on", function()
    local renamed = table.concat({
      'local machine = require "lookout.core.submit_machine"',
      "local function reconcile(t, queried_at)",
      '  if machine.transition(t.submission.state, { kind = "replaced" }).ok then end',
      "  local u = machine.unmatched(t.submission.state, queried_at)",
      '  local s = require("lookout.core.submit_machine").transition(t.submission.state, { kind = "send" })',
      "  local m = machine",
      '  return m.transition(t.submission.state, { kind = "send" }).ok',
      "end",
    }, "\n")
    local got = lc1_steps(renamed)
    eq({ 3, 5, 6 }, lines(got))
    eq({ "machine.transition", 'require("lookout.core.submit_machine")', "machine" }, vim.tbl_map(function(u)
      return u.call
    end, got.unbound))
    eq({ transition = 1, unmatched = 1 }, got.calls)
  end)

  it("flags the machine required through pcall, or by its name held in a local: the scan cannot follow its steps", function()
    local hidden = table.concat({
      'local ok, m = pcall(require, "lookout.core.submit_machine")',
      'if m.transition(state, { kind = "replaced" }).ok then end',
      'local name = "lookout.core.submit_machine"',
      "local n = require(name)",
    }, "\n")
    local got = lc1_steps(hidden)
    eq({ 1, 3 }, lines(got))
    eq('"lookout.core.submit_machine" outside a direct require', got.unbound[1].call)
  end)

  it("passes a step bound to a local and branched on its next action; a mention in a comment or string is no call", function()
    local clean = table.concat({
      'local submit_machine = require("lookout.core.submit_machine")',
      "local function reconcile(t, queried_at)",
      '  local s = submit_machine.transition(t.submission.state, { kind = "match" })',
      "  local u = submit_machine.unmatched(t.submission.state, queried_at)",
      '  if u.next == "replace" then',
      "    return replace(t, u.state.record)",
      "  end",
      "  -- if submit_machine.transition(state, e).ok then",
      '  say("submit_machine.unmatched(state, 1).next")',
      "end",
    }, "\n")
    local got = lc1_steps(clean)
    eq({}, got.unbound)
    eq({ { transition = 1, unmatched = 1 }, 1 }, { got.calls, got.next_reads })
  end)

  it("every orchestrator file binds each LC-1 step it takes to a local, and comments.lua still takes both and reads next", function()
    local files = source.files("orchestrator")
    truthy(vim.tbl_contains(files, "lua/lookout/orchestrator/comments.lua"), "the scan reads comments.lua")
    local offenders = {}
    for _, rel in ipairs(files) do
      for _, u in ipairs(lc1_steps(source.read(rel)).unbound) do
        offenders[#offenders + 1] = ("%s:%d %s"):format(rel, u.line, u.call)
      end
    end
    eq({}, offenders)
    local comments = lc1_steps(source.read("lua/lookout/orchestrator/comments.lua"))
    truthy(comments.calls.transition >= 1, "comments.lua calls submit_machine.transition")
    truthy(comments.calls.unmatched >= 1, "comments.lua calls submit_machine.unmatched")
    truthy(comments.next_reads >= 1, "comments.lua reads a step's next")
  end)
end)

---The name Item drift had before the rename (SC-007).
local RETIRED = "Draft" .. "Drift"

---The placement rule's names before core/placement.lua took it over: core's anchor module, its functions
---and its spec, and what drafts and notes placed.
local RETIRED_PLACEMENT = vim.tbl_map(table.concat, {
  { "core", "/anchor" }, { "core", ".anchor" }, { "anchor", ".capture" }, { "anchor", ".relocate" },
  { "anchor", "_spec" }, { "drafts", ".relocation" }, { "drafts", ".place" }, { "drafts", ".place_all" },
  { "notes", ".place" },
})

---Every file under the repo-relative directory `root`, or `root` itself when it is a file; the plugins
---scripts/fetch-test-deps.sh puts in tests/deps are not lookout's.
---@param root string
---@return string[]
local function files_under(root)
  if vim.fn.isdirectory(source.ROOT .. "/" .. root) == 0 then
    return { root }
  end
  local out = {}
  for _, f in ipairs(vim.fn.globpath(source.ROOT .. "/" .. root, "**/*", false, true)) do
    local rel = vim.fs.normalize(f):sub(#source.ROOT + 2)
    if vim.fn.isdirectory(f) == 0 and not vim.startswith(rel, "tests/deps/") then
      out[#out + 1] = rel
    end
  end
  return out
end

---The lines of `text` that hold one of `names` as a whole word, as "line N: name".
---@param text string
---@param names string[]
---@return string[]
local function mentions(text, names)
  local found = {}
  for n, line in ipairs(vim.split(text, "\n", { plain = true })) do
    for _, name in ipairs(names) do
      if line:find("%f[%w_]" .. vim.pesc(name) .. "%f[^%w_]") then
        found[#found + 1] = ("line %d: %s"):format(n, name)
      end
    end
  end
  return found
end

---`mentions` over every file under `roots`, as "file line N: name". Fails when a root holds no file.
---@param roots string[]
---@param names string[]
---@return string[]
local function mentions_under(roots, names)
  local found = {}
  for _, root in ipairs(roots) do
    local files = files_under(root)
    truthy(#files > 0, "the scan reads at least one file under " .. root)
    for _, rel in ipairs(files) do
      for _, m in ipairs(mentions(source.read(rel), names)) do
        found[#found + 1] = rel .. " " .. m
      end
    end
  end
  return found
end

describe("SC-007: the retired names", function()
  it("finds a retired name in code, a comment or a type, as a whole word only", function()
    local text = table.concat({
      "---@param at lookout." .. RETIRED,
      "-- the " .. RETIRED .. " of a note",
      "local Old" .. RETIRED .. "s = 1",
      "---@param at lookout.ItemDrift",
    }, "\n")
    eq({ "line 1: " .. RETIRED, "line 2: " .. RETIRED }, mentions(text, { RETIRED }))
    local place = "drafts" .. ".place"
    eq({ "line 1: " .. place }, mentions(place .. "(d, at)\n" .. place .. "ment", { place }))
  end)

  it("AS-013: no code, test or user doc names Item drift by its retired name", function()
    eq({}, mentions_under({ "lua", "tests", "doc", "README.md" }, { RETIRED }))
  end)

  it("AS-013: CONTEXT.md names it once, on Item drift's _Avoid_ line, as the retired name", function()
    local context = source.read("CONTEXT.md")
    local _, count = context:gsub(RETIRED, "")
    eq(1, count)
    local entry = context:match("\n%*%*Item drift%*%*:\n(.-)\n\n")
    truthy(entry, "CONTEXT.md defines Item drift")
    local avoid = ("\n" .. entry .. "\n"):match("\n_Avoid_: ([^\n]*)\n") or ""
    truthy(avoid:find(RETIRED, 1, true), "the _Avoid_ line names it: " .. avoid)
    truthy(avoid:find("retired", 1, true), "the _Avoid_ line calls it retired: " .. avoid)
  end)

  it("nothing names the anchor module, or the placement functions of drafts and notes, that core/placement replaced", function()
    eq({}, mentions_under(
      { "lua", "tests", "doc", "README.md", "CONTEXT.md", "docs/adr/0027-illegal-states-unrepresentable.md" },
      RETIRED_PLACEMENT
    ))
  end)
end)

---Annotated but declared nowhere before the refactor began (add7b10), so no new diagnostic.
local UNDECLARED_BEFORE = { ["lookout.FileStatus"] = true }

---The `lookout.*` types a source's annotations (`---@`, `---|`) declare and use. A type's last segment
---starts with a capital, which tells it from a module's name in the prose beside it.
---@param src string
---@return { declared: string[], used: string[] }
local function annotated_types(src)
  local declared, used = {}, {}
  for _, line in ipairs(vim.split(src, "\n", { plain = true })) do
    local annotation = line:match("%-%-%-[@|].*$")
    if annotation then
      declared[#declared + 1] = annotation:match("^%-%-%-@alias%s+(lookout[%w_.]+)")
        or annotation:match("^%-%-%-@class%s+(lookout[%w_.]+)")
      for name in annotation:gmatch("%f[%w_.]lookout[%w_.]+") do
        name = name:gsub("%.+$", "")
        if name:match("%.%u[%w_]*$") then
          used[#used + 1] = name
        end
      end
    end
  end
  return { declared = declared, used = used }
end

---The types `srcs` (file → source) use and none declares, as "file: name", each once and sorted.
---@param srcs table<string, string>
---@return string[]
local function undeclared(srcs)
  local declared, used = {}, {}
  for rel, src in pairs(srcs) do
    local types = annotated_types(src)
    for _, name in ipairs(types.declared) do
      declared[name] = true
    end
    for _, name in ipairs(types.used) do
      used[rel .. ": " .. name] = name
    end
  end
  local out = {}
  for at, name in pairs(used) do
    if not (declared[name] or UNDECLARED_BEFORE[name]) then
      out[#out + 1] = at
    end
  end
  table.sort(out)
  return out
end

-- The diagnostic a type's rename can add is a name used and declared nowhere (undefined-doc-name). This
-- holds that one on every run; it is no LuaLS run, which neither the suite nor CI has (ADR-0027).
describe("the types annotations name", function()
  it("finds a type used under a name nothing declares, in a param, a union line or after code", function()
    eq({ "a.lua: lookout." .. RETIRED, "b.lua: lookout.Gone" }, undeclared({
      ["a.lua"] = "---@param at lookout." .. RETIRED .. "\n---@param d lookout.Drift from lookout.core.drift.",
      ["b.lua"] = "---@alias lookout.ItemDrift\n---| { drift: lookout.Gone }\nlocal x ---@type lookout.ItemDrift?",
      ["c.lua"] = "---@class lookout.Drift\n-- a lookout.Comment is no annotation",
    }))
  end)

  it("AS-014: every lookout type an annotation names is declared, ItemDrift once", function()
    local srcs, item_drift = {}, 0
    for _, rel in ipairs(source.files("")) do
      srcs[rel] = source.read(rel)
      for _, name in ipairs(annotated_types(srcs[rel]).declared) do
        item_drift = item_drift + (name == "lookout.ItemDrift" and 1 or 0)
      end
    end
    eq(1, item_drift)
    eq({}, undeclared(srcs))
  end)
end)
