-- Dependency direction (ADR-0001, ADR-0011, ADR-0022), held structurally over the static require graph of
-- lua/lookout/** that tests/architecture/source.lua reads from the tokens: comments and strings never
-- count, every spelling of a require does, and a require whose module name is computed is itself a
-- finding (it would hide an edge from every rule below). lua/lookout/core is held by
-- tests/core/purity_spec.lua (INV-1), not here.
--
-- Rules:
--   orchestrators  ADR-0001 "Module graph": an orchestrator requires only lookout.core.*, lookout.types,
--                  lookout.async and the orchestrator edges session → object_store, and review and comments → their
--                  own parts (ADR-0035), which require no orchestrator themselves. None requires lookout.shell.*,
--                  a wiring module or another orchestrator.
--   shell          a shell adapter requires no orchestrator, wiring module, init.lua or health.lua: the
--                  composition root (init.lua, the wiring modules) wires adapters to orchestrators, never
--                  the reverse (ADR-0001 "Composition root").
--   wiring         no wiring module requires another; wiring/shared (helpers, not a wiring module) may be
--                  required by all and requires none (ADR-0001: Review's parts and the catch-up reach
--                  wiring/comments and wiring/history through the ReviewSeam, not a require).
--   setup          the composition root's parts (lookout.setup.*) are init.lua's: no orchestrator, shell adapter or
--                  wiring module requires one, and none requires a wiring module (ADR-0035).
--   object buffers ADR-0011 and ADR-0022: shell/object_buf and shell/fugitive run no git and start no
--                  process. Neither reaches lookout.shell.process, git, gh or ports through any chain of
--                  requires; with tests/architecture/owners_spec.lua (only shell/process.lua starts a
--                  process) that is "runs no git", held at the seam.
--   optional       ADR-0011: an optional plugin (telescope, relay) is never required while a module
--                  loads, and neither is shell/picker_telescope, the backend that requires telescope.
--   computed       only the loaders may require a computed name: shell/optional_plugin (the optional
--                  plugins, ADR-0011) and init.lua (the WIRING modules, by name).

local source = require("architecture.source")

local ORCHESTRATOR_EDGES = {
  ["lookout.orchestrator.session"] = { ["lookout.orchestrator.object_store"] = true },
  ["lookout.orchestrator.comments"] = {
    ["lookout.orchestrator.comments_reads"] = true,
    ["lookout.orchestrator.comments_submission"] = true,
  },
  ["lookout.orchestrator.review"] = {
    ["lookout.orchestrator.review_checkout"] = true,
    ["lookout.orchestrator.review_edits"] = true,
    ["lookout.orchestrator.review_links"] = true,
    ["lookout.orchestrator.review_loads"] = true,
    ["lookout.orchestrator.review_pick"] = true,
    ["lookout.orchestrator.review_reads"] = true,
    ["lookout.orchestrator.review_record"] = true,
  },
}

local NO_PROCESS = { "lookout.shell.process", "lookout.shell.git", "lookout.shell.gh", "lookout.shell.ports" }

local OPTIONAL = { "telescope", "relay" }

---Files that may require a computed module name, and why.
local LOADERS = {
  ["lua/lookout/shell/optional_plugin.lua"] = "the optional-plugin loader (ADR-0011)",
  ["lua/lookout/init.lua"] = "installed(name): the WIRING modules, each by its name",
}

---@param name string
---@param prefix string
---@return boolean
local function under(name, prefix)
  return name == prefix or vim.startswith(name, prefix .. ".")
end

---Why an orchestrator may not require `name`, or nil when it may.
---@param from string  the orchestrator's module
---@param name string
---@return string?
local function orchestrator_refuses(from, name)
  if vim.startswith(name, "lookout.core.") or under(name, "lookout.types") or name == "lookout.async" then
    return nil
  elseif (ORCHESTRATOR_EDGES[from] or {})[name] then
    return nil
  elseif under(name, "lookout.orchestrator") then
    return "another orchestrator outside the allowed edges"
  elseif under(name, "lookout.shell") then
    return "the shell"
  end
  return "outside lookout.core, lookout.types and lookout.async"
end

---Why a shell adapter may not require `name`, or nil when it may.
---@param name string
---@return string?
local function shell_refuses(name)
  if under(name, "lookout.orchestrator") then
    return "an orchestrator"
  elseif under(name, "lookout.wiring") then
    return "a wiring module"
  elseif name == "lookout" or name == "lookout.health" or under(name, "lookout.setup") then
    return "the composition root or the health check"
  end
  return nil
end

---Why a wiring module may not require `name`, or nil when it may.
---@param from string
---@param name string
---@return string?
local function wiring_refuses(from, name)
  if under(name, "lookout.setup") then
    return "the composition root's own part"
  elseif not under(name, "lookout.wiring") then
    return nil
  elseif from == "lookout.wiring.shared" then
    return "wiring/shared requires no wiring module"
  elseif name ~= "lookout.wiring.shared" then
    return "another wiring module"
  end
  return nil
end

---The findings in one file's source, as "line N: what".
---@param rel string
---@param src string
---@return string[]
local function violations(rel, src)
  local from, found = source.module_of(rel), {}
  local function report(line, what)
    found[#found + 1] = ("line %d: %s"):format(line, what)
  end
  for _, r in ipairs(source.requires(source.tokenize(src))) do
    local name = r.name
    if name == nil then
      if not LOADERS[rel] then
        report(r.line, "require of a computed module name")
      end
    else
      local why
      if vim.startswith(from, "lookout.orchestrator.") then
        why = orchestrator_refuses(from, name)
      elseif vim.startswith(from, "lookout.shell.") then
        why = shell_refuses(name)
      elseif vim.startswith(from, "lookout.wiring.") then
        why = wiring_refuses(from, name)
      elseif vim.startswith(from, "lookout.setup.") and under(name, "lookout.wiring") then
        why = "a wiring module"
      end
      if why then
        report(r.line, ('require("%s"): %s'):format(name, why))
      end
      local optional = name == "lookout.shell.picker_telescope"
        or vim.iter(OPTIONAL):any(function(p)
          return under(name, p)
        end)
      if optional and r.at_load then
        report(r.line, ('require("%s") while the module loads'):format(name))
      end
    end
  end
  return found
end

describe("dependency scan", function()
  local function flags(rel, src, what)
    local found = violations(rel, src)
    truthy(
      vim.iter(found):any(function(v)
        return v:find(what, 1, true) ~= nil
      end),
      ("expected %q among %s for %s"):format(what, vim.inspect(found), src)
    )
  end

  local function passes(rel, src)
    eq({}, violations(rel, src), src)
  end

  local ORCH = "lua/lookout/orchestrator/overlay.lua"

  it("flags an orchestrator requiring the shell, a wiring module or a peer, in any spelling", function()
    flags(ORCH, 'local git = require("lookout.shell.git")', 'require("lookout.shell.git"): the shell')
    flags(ORCH, "local p = require 'lookout.shell.process'", 'require("lookout.shell.process"): the shell')
    flags(ORCH, "local n = require [[lookout.shell.notify]]", 'require("lookout.shell.notify"): the shell')
    flags(ORCH, 'local ok, s = pcall(require, "lookout.shell.store")', 'require("lookout.shell.store"): the shell')
    flags(ORCH, 'local r = require("lookout.orchestrator.review")', "another orchestrator")
    flags(ORCH, 'local w = require("lookout.wiring.overlay")', "outside lookout.core")
    flags(ORCH, 'local l = require("lookout")', "outside lookout.core")
    flags(ORCH, 'local x = require("plenary.async")', "outside lookout.core")
  end)

  it("allows only session → object_store, and review and comments → their own parts between orchestrators", function()
    passes("lua/lookout/orchestrator/session.lua", 'local o = require("lookout.orchestrator.object_store")')
    passes("lua/lookout/orchestrator/review.lua", 'local l = require("lookout.orchestrator.review_loads")')
    flags("lua/lookout/orchestrator/review.lua", 'local b = require("lookout.orchestrator.branch_review")', "another orchestrator")
    flags("lua/lookout/orchestrator/review_links.lua", 'local r = require("lookout.orchestrator.review_reads")', "another orchestrator")
    flags("lua/lookout/orchestrator/comments.lua", 'local r = require("lookout.orchestrator.review_record")', "another orchestrator")
    flags("lua/lookout/orchestrator/review.lua", 'local o = require("lookout.orchestrator.object_store")', "another orchestrator")
    flags("lua/lookout/orchestrator/comments.lua", 'local b = require("lookout.orchestrator.branch_review")', "another orchestrator")
    passes("lua/lookout/orchestrator/comments.lua", 'local s = require("lookout.orchestrator.comments_submission")')
    flags("lua/lookout/orchestrator/review.lua", 'local r = require("lookout.orchestrator.comments_reads")', "another orchestrator")
    flags("lua/lookout/orchestrator/object_store.lua", 'local s = require("lookout.orchestrator.session")', "another orchestrator")
  end)

  it("allows an orchestrator the core, the types and async", function()
    passes(ORCH, [[
local async = require("lookout.async")
local result = require("lookout.core.result")
local t = require("lookout.types.overlay")
]])
  end)

  it("flags a computed module name, the spelling that would hide an edge", function()
    flags(ORCH, 'local git = require("lookout.shell" .. ".git")', "require of a computed module name")
    flags(ORCH, "local m = require(name)", "require of a computed module name")
    flags("lua/lookout/shell/peek.lua", "local m = pcall(require, name)", "require of a computed module name")
    flags("lua/lookout/shell/peek.lua", "local r = require; r('lookout.shell.git')", "require of a computed module name")
  end)

  it("flags a shell adapter requiring an orchestrator, a wiring module or the composition root", function()
    local shell = "lua/lookout/shell/peek.lua"
    flags(shell, 'local s = require("lookout.orchestrator.session")', "an orchestrator")
    flags(shell, 'local w = require("lookout.wiring.shared")', "a wiring module")
    flags(shell, 'local l = require("lookout")', "the composition root")
    flags(shell, 'local l = require("lookout.setup.sessions")', "the composition root")
    passes(shell, 'local sb = require("lookout.shell.safe_buf")\nlocal t = require("lookout.core.text")')
  end)

  it("flags a wiring module requiring another, wiring/shared aside", function()
    flags("lua/lookout/wiring/comments.lua", 'local r = require("lookout.wiring.review")', "another wiring module")
    passes("lua/lookout/wiring/comments.lua", 'local s = require("lookout.wiring.shared")')
    flags("lua/lookout/wiring/shared.lua", 'local s = require("lookout.wiring.review")', "wiring/shared requires no wiring module")
  end)

  it("flags the composition root's parts required by a wiring module or an orchestrator, and one requiring a wiring module", function()
    local use = 'local s = require("lookout.setup.review_seam")'
    flags("lua/lookout/wiring/comments.lua", use, "the composition root's own part")
    flags(ORCH, use, "outside lookout.core, lookout.types and lookout.async")
    passes("lua/lookout/init.lua", use)
    flags("lua/lookout/setup/review_seam.lua", 'local r = require("lookout.wiring.review")', "a wiring module")
  end)

  it("flags an optional plugin required while a module loads, and allows it inside a function", function()
    local shell = "lua/lookout/shell/picker.lua"
    flags(shell, 'local t = require("telescope")', 'require("telescope") while the module loads')
    flags(shell, 'local a = require("telescope.actions")', 'require("telescope.actions") while the module loads')
    flags(shell, 'local r = require("relay")', 'require("relay") while the module loads')
    flags(shell, 'local b = require("lookout.shell.picker_telescope")', "while the module loads")
    flags(shell, "if x then local t = require('telescope') end", "while the module loads")
    passes(shell, [[
local function pick()
  if x then
    for _, v in ipairs(t) do
      require("lookout.shell.picker_telescope").pick(v)
    end
  end
end
local M = { f = function() return require("telescope.actions") end }
]])
  end)

  it("ignores comments and strings", function()
    passes(ORCH, [=[
-- local git = require("lookout.shell.git")
--[[ require("lookout.orchestrator.review") ]]
local s = 'require("lookout.shell.process")'
]=])
  end)
end)

describe("ADR-0001, ADR-0011: lua/lookout's dependency direction", function()
  local files = vim.tbl_filter(function(rel)
    return not vim.startswith(rel, "lua/lookout/core/")
  end, source.files(""))

  it("scans the orchestrators, the shell, the wiring modules and init.lua", function()
    for _, want in ipairs({
      "lua/lookout/init.lua",
      "lua/lookout/orchestrator/session.lua",
      "lua/lookout/setup/review_seam.lua",
      "lua/lookout/shell/object_buf.lua",
      "lua/lookout/wiring/shared.lua",
    }) do
      truthy(vim.tbl_contains(files, want), want .. " scanned, got " .. vim.inspect(files))
    end
  end)

  for _, rel in ipairs(files) do
    it(rel .. " requires only along the allowed directions", function()
      eq({}, violations(rel, source.read(rel)), rel)
    end)
  end

  it("ADR-0011, ADR-0022: object_buf and fugitive reach no process, git, gh or ports through any require chain", function()
    local g = source.graph()
    for _, from in ipairs({ "lookout.shell.object_buf", "lookout.shell.fugitive" }) do
      truthy(g[from] ~= nil, from .. " is in the graph")
      local reached = source.reachable(g, from)
      for _, banned in ipairs(NO_PROCESS) do
        eq(nil, reached[banned], ("%s reaches %s"):format(from, banned))
      end
    end
  end)

  it("the reachability check sees a chain of requires, not only a direct one", function()
    local g = {
      ["lookout.shell.object_buf"] = { "lookout.shell.fugitive" },
      ["lookout.shell.fugitive"] = { "lookout.shell.safe_buf", "lookout.shell.helper" },
      ["lookout.shell.helper"] = { "lookout.shell.process" },
    }
    truthy(source.reachable(g, "lookout.shell.object_buf")["lookout.shell.process"], "two requires away")
    eq(nil, source.reachable(g, "lookout.shell.fugitive")["lookout.shell.object_buf"])
  end)
end)
