-- SC-009 (FR-009, AS-004): "replace, don't layer". No test of a rule the deepen-placement-async refactor
-- moved into the core needs a git or gh process, a buffer or a temporary repository, read through
-- tests/architecture/source.lua's tokenizer, so comments and string contents never count.
--
--   MOVED_RULE_SPECS  the spec of every core module that gained a moved rule. A Task that moves a rule into
--                     another core module adds its spec here; a listed spec that is gone fails the scan.
--   requires          fail closed: only lookout.core.*, core.support.* and the PURE_HELPERS below. Every
--                     other name, and a computed one, is flagged.
--   reach             no access to FORBIDDEN, whole or by field, and none that would hide one: a namespace
--                     holding them used as a value or indexed by a computed key, a function called by name,
--                     an Ex command, or a file loaded without require.
--   helpers           every helper a scanned spec may require is held to the same rules, but for the named
--                     reads in HELPER_READS.
--
-- The edge's own specs (tests/shell, tests/orchestrator, tests/wiring) require no core module holding a
-- moved rule, except the EDGE_INPUTS that build their inputs: a moved rule is decided by its core spec only.

local source = require("architecture.source")

local MOVED_RULE_SPECS = vim.tbl_map(function(name)
  return ("tests/core/%s_spec.lua"):format(name)
end, {
  "git_parse", "gh_mutation", "gh_parse", "gh_json", "gh_run", "time", "store_parse", "store_merge", "relay_item", "threads", "target",
  "history", "review", "drift", "hunks", "placement", "placement_span", "first_ranges", "submit_machine",
  "submit", "compose", "drafts", "notes", "content", "review_span", "private_checkouts", "inline",
  "overlay_buffer", "log", "peek_card", "submit_summary", "target_kind", "key_clashes", "review_keys", "pr_line", "pane_file", "review_files", "panel", "review_pages", "review_loaded", "checkout_mode", "review_doc",
})

local PURE_HELPERS = { "support.gen", "support.results", "support.patch", "support.display", "support.lua_lexer", "support.clash_oracle", "architecture.source" }

---Processes, buffers and temporary files: each name, and every field of it.
local FORBIDDEN = {
  "vim.api", "vim.system", "vim.uv", "vim.loop", "vim.fn.system", "vim.fn.systemlist", "vim.fn.jobstart",
  "vim.fn.termopen", "vim.fn.tempname", "vim.fn.bufadd", "vim.fn.bufload", "io.popen", "os.execute", "os.tmpname",
  -- the same reached by name, by an Ex command or by loading a file past the require rule
  "vim.cmd", "vim.call", "vim.fn.call", "_G", "dofile", "loadfile",
}

---Namespaces that hold a forbidden name: used as a value or indexed by a computed key, they hide it.
local HIDING_ROOTS = { "vim", "vim.fn", "io", "os" }

---The forbidden-looking reads a helper is allowed: support.display reads a window's title and footer.
local HELPER_READS = { ["tests/support/display.lua"] = { ["vim.api.nvim_win_get_config"] = true } }

---The core modules an edge spec requires to build its inputs, never to decide a moved rule.
local EDGE_INPUTS = {
  ["tests/wiring/review_wiring_spec.lua"] = { "review_doc" },
  ["tests/orchestrator/branch_review_spec.lua"] = { "review_doc" },
  ["tests/orchestrator/placements_spec.lua"] = { "review_doc" },
  ["tests/shell/store_spec.lua"] = { "review_doc" },
  ["tests/orchestrator/comments_spec.lua"] = { "review_doc", "store_merge", "submit", "target" },
  ["tests/orchestrator/history_spec.lua"] = { "history" }, -- its fake cache joins lists by the adapter's own rule
  ["tests/orchestrator/review_record_spec.lua"] = { "review" },
  ["tests/orchestrator/review_state_spec.lua"] = { "review_doc", "store_merge" },
  ["tests/orchestrator/targets_spec.lua"] = { "target" },
  ["tests/shell/file_pane_spec.lua"] = { "inline" },
  ["tests/shell/gh_spec.lua"] = { "submit" },
  ["tests/shell/ports_spec.lua"] = { "log", "submit" },
  ["tests/shell/process_spec.lua"] = { "log" }, -- the ring its runs are appended to
  ["tests/shell/relay_spec.lua"] = { "relay_item" },
  ["tests/shell/review_keys_spec.lua"] = { "review_keys" }, -- every action, and the text g? opens with
  ["tests/shell/submit_view_spec.lua"] = { "submit" },
}

---The specs that pin what a user sees, by what they pin (AS-005).
local BEHAVIOUR_SPECS = {
  messages = "tests/matrix/notify_text_spec.lua",
  signs = "tests/acceptance/comments_spec.lua",
  ["panel lines"] = "tests/acceptance/review_panel_spec.lua",
  keys = "tests/acceptance/review_keys_spec.lua",
  ["stored-file bytes"] = "tests/matrix/store_writes_spec.lua",
}

---@param name string?  a required module; nil when its name is computed
---@return boolean
local function pure_module(name)
  return name ~= nil
    and (
      vim.startswith(name, "lookout.core.")
      or vim.startswith(name, "core.support.")
      or vim.tbl_contains(PURE_HELPERS, name)
    )
end

---What `chain` reaches that a moved rule's test may not, or nil.
---@param chain string
---@return string?
local function forbidden(chain)
  for _, name in ipairs(FORBIDDEN) do
    if chain == name or vim.startswith(chain, name .. ".") or vim.startswith(chain, name .. "[") then
      return chain
    end
  end
  for _, root in ipairs(HIDING_ROOTS) do
    if chain == root or chain == root .. "[?]" then
      return chain .. " hides what it reaches"
    end
  end
  return nil
end

---The SC-009 violations of one source, as "line N: what": its requires first, then what it reaches.
---@param src string
---@param reads table<string, true>?  chains allowed all the same (HELPER_READS)
---@return string[]
local function violations(src, reads)
  local tokens, found = source.tokenize(src), {}
  for _, r in ipairs(source.requires(tokens)) do
    if not pure_module(r.name) then
      found[#found + 1] = ("line %d: require of %s"):format(r.line, r.name or "a computed name")
    end
  end
  for _, c in ipairs(source.chains(tokens)) do
    local what = not (reads and reads[c.chain]) and forbidden(c.chain)
    if what then
      found[#found + 1] = ("line %d: %s"):format(c.line, what)
    end
  end
  return found
end

---@param rel string
---@return boolean
local function exists(rel)
  return vim.fn.filereadable(source.ROOT .. "/" .. rel) == 1
end

---Every violation of `files` as "file line N: what"; a file that is gone is one.
---@param files string[]
---@return string[]
local function offenders(files)
  local out = {}
  for _, rel in ipairs(files) do
    for _, v in ipairs(exists(rel) and violations(source.read(rel), HELPER_READS[rel]) or { "is missing" }) do
      out[#out + 1] = rel .. " " .. v
    end
  end
  return out
end

---The files under tests/<dir> matching `glob`, repo-relative.
---@param dir string
---@param glob string
---@return string[]
local function under(dir, glob)
  return vim.tbl_map(function(f)
    return vim.fs.normalize(f):sub(#source.ROOT + 2)
  end, vim.fn.globpath(source.ROOT .. "/tests/" .. dir, glob, false, true))
end

---The testcases a spec declares: its calls of `it`.
---@param rel string
---@return integer
local function testcases(rel)
  return #vim.tbl_filter(function(c)
    return c.chain == "it"
  end, source.chains(source.tokenize(source.read(rel))))
end

---The core modules of MOVED_RULE_SPECS that `src` requires, by short name, sorted, each once.
---@param src string
---@return string[]
local function moved_modules(src)
  local seen = {}
  for _, r in ipairs(source.requires(source.tokenize(src))) do
    local short = r.name and r.name:match("^lookout%.core%.([%w_]+)$")
    if short and vim.tbl_contains(MOVED_RULE_SPECS, ("tests/core/%s_spec.lua"):format(short)) then
      seen[short] = true
    end
  end
  local out = vim.tbl_keys(seen)
  table.sort(out)
  return out
end

describe("SC-009 scan", function()
  local function flags(src, what)
    local found = violations(src)
    truthy(#found > 0, ("expected %s to be flagged in %q"):format(what, src))
    truthy(table.concat(found, "\n"):find(what, 1, true), ("expected %q among %s"):format(what, vim.inspect(found)))
  end

  it("flags every require outside the pure ones, in each spelling, and a computed name", function()
    for _, name in ipairs({
      "support.world", "support.repo", "support.system", "support.gh", "support.fake_git", "support.driver",
      "support.bench", "acceptance.support.comments_world", "orchestrator.support.review_world", "lookout.shell.git",
      "lookout.orchestrator.review", "lookout.wiring.history", "lookout", "lookout.async", "lookout.core", "ffi",
    }) do
      flags(('local m = require("%s")'):format(name), "require of " .. name)
      flags(('local m = require "%s"'):format(name), "require of " .. name)
      flags(('local ok, m = pcall(require, "%s")'):format(name), "require of " .. name)
    end
    flags('local m = require("support." .. name)', "require of a computed name")
  end)

  it("flags every forbidden name, called, passed on, read by a field or by a string key", function()
    for _, name in ipairs(FORBIDDEN) do
      flags(name .. "(x)", name)
      flags("local f = " .. name, name)
      flags(name .. ".field(x)", name .. ".field")
      flags(name .. "[key](x)", name .. "[?]")
      local base, last = name:match("^(.+)%.([%w_]+)$")
      if base then
        flags(('%s["%s"](x)'):format(base, last), name)
      end
    end
  end)

  it("flags a namespace that would hide a forbidden name: used as a value or indexed by a computed key", function()
    for _, root in ipairs(HIDING_ROOTS) do
      flags("local alias = " .. root, root .. " hides")
      flags(root .. "[key](x)", root .. "[?] hides")
    end
  end)

  it("passes a pure spec: allowed requires and pure vim, os and io reads; comments and strings never count", function()
    eq({}, violations(table.concat({
      'local time = require("lookout.core.time")',
      'local fx = require "core.support.review_doc"',
      'local gen = require("support.gen")',
      'local results, patch = require("support.results"), require("support.patch")',
      'local display, source = require("support.display"), require("architecture.source")',
      "-- vim.system({ 'git' }) and require('support.repo') in a comment",
      'eq("vim.api.nvim_create_buf(false, true)", vim.trim(s))',
      'eq(os.date("!%Y", 0), vim.fn.strchars(time.format_utc(0)))',
      'io.stderr:write("seed")',
      "fx.vim.api()",
    }, "\n")))
  end)

  it("controls: v1's edge tests are flagged: one on a real repository, one starting a process, one on a buffer", function()
    eq({ "line 1: require of support.repo", "line 2: require of lookout.shell.git" }, violations(table.concat({
      'local repo = require("support.repo")',
      'local git = require("lookout.shell.git")',
      'it("diff_files answers a copy with its source", function()',
      "  local dir = repo.init()",
      '  repo.git(dir, { "commit", "-m", "copy" })',
      "end)",
    }, "\n")))
    eq({ "line 2: vim.system" }, violations(table.concat({
      'it("reads major.minor.patch from git\'s report", function()',
      '  local out = vim.system({ "git", "--version" }):wait()',
      "end)",
    }, "\n")))
    eq({ "line 2: vim.api.nvim_create_buf" }, violations(table.concat({
      'it("a note on lines an edit moved follows them", function()',
      "  local buf = vim.api.nvim_create_buf(false, true)",
      "end)",
    }, "\n")))
  end)

  it("a listed spec that is gone is an offender", function()
    eq({ "tests/core/no_such_spec.lua is missing" }, offenders({ "tests/core/no_such_spec.lua" }))
  end)

  it("no moved rule's spec starts a process, makes a buffer or a temporary file, or requires what could", function()
    eq({}, offenders(MOVED_RULE_SPECS))
  end)

  it("no helper those specs may require does either", function()
    local helpers = under("core/support", "**/*.lua")
    truthy(#helpers > 0, "the scan reads tests/core/support")
    for _, name in ipairs(PURE_HELPERS) do
      helpers[#helpers + 1] = ("tests/%s.lua"):format((name:gsub("%.", "/")))
    end
    eq({}, offenders(helpers))
  end)
end)

describe("the moved rules' tests", function()
  it("AS-004: a moved rule is tested in its core spec, and no edge spec requires its module but to build inputs", function()
    for _, rel in ipairs(MOVED_RULE_SPECS) do
      truthy(testcases(rel) > 0, rel .. " declares testcases")
      truthy(vim.tbl_contains(moved_modules(source.read(rel)), rel:match("([%w_]+)_spec%.lua$")), rel .. " requires its module")
    end
    local used = {}
    for _, dir in ipairs({ "shell", "orchestrator", "wiring" }) do
      local specs = under(dir, "**/*_spec.lua")
      truthy(#specs > 0, "the scan reads tests/" .. dir)
      for _, rel in ipairs(specs) do
        local modules = moved_modules(source.read(rel))
        used[rel] = #modules > 0 and modules or nil
      end
    end
    eq(EDGE_INPUTS, used)
  end)

  -- Those specs assert the behaviour itself; this holds that they stay in the whole-suite run that decides
  -- AS-005.
  it("AS-005: the specs pinning messages, signs, panel lines, keys and stored bytes are in the whole-suite run", function()
    truthy(source.read(".github/workflows/test.yml"):find("nvim -l tests/run.lua --all", 1, true), "CI runs --all")
    for what, rel in pairs(BEHAVIOUR_SPECS) do
      truthy(exists(rel) and testcases(rel) > 0, ("%s pins the %s"):format(rel, what))
    end
  end)
end)
