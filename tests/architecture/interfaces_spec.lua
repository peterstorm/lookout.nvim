-- Each module interface declared in lua/lookout/types (a `---@class lookout.<Name>Module`) against the module: it
-- declares every name the module exports, and none it does not. LuaLS reads the declarations and never compares them,
-- so a function added to a module was left out of its interface until this did (#29).

local source = require("architecture.source")
local sorted = require("support.sorted").list

---Declared interface → the module it is of.
local MODULES = {
  ["lookout.ComposeModule"] = "lookout.core.compose",
  ["lookout.ContentModule"] = "lookout.core.content",
  ["lookout.DraftsModule"] = "lookout.core.drafts",
  ["lookout.DriftModule"] = "lookout.core.drift",
  ["lookout.HistoryCoreModule"] = "lookout.core.history",
  ["lookout.HunksModule"] = "lookout.core.hunks",
  ["lookout.InlineModule"] = "lookout.core.inline",
  ["lookout.MappingModule"] = "lookout.core.mapping",
  ["lookout.NotesModule"] = "lookout.core.notes",
  ["lookout.PanelModule"] = "lookout.core.panel",
  ["lookout.PlacementModule"] = "lookout.core.placement",
  ["lookout.PlacementsModule"] = "lookout.orchestrator.placements",
  ["lookout.RelayItemModule"] = "lookout.core.relay_item",
  ["lookout.RepoCoreModule"] = "lookout.core.repo",
  ["lookout.ReviewCoreModule"] = "lookout.core.review",
  ["lookout.ReviewDocModule"] = "lookout.core.review_doc",
  ["lookout.ReviewKeysModule"] = "lookout.core.review_keys",
  ["lookout.ReviewStateModule"] = "lookout.orchestrator.review_state",
  ["lookout.StoreMergeModule"] = "lookout.core.store_merge",
  ["lookout.StoreModule"] = "lookout.shell.store",
  ["lookout.StoreParseModule"] = "lookout.core.store_parse",
  ["lookout.TargetCoreModule"] = "lookout.core.target",
  ["lookout.TargetsModule"] = "lookout.orchestrator.targets",
  ["lookout.ThreadsModule"] = "lookout.core.threads",
  ["lookout.placements.MachineModule"] = "lookout.core.placements_machine",
}

---The fields of every module interface `src` declares. A class's fields are the `---@field` lines of the comment
---block it opens; prose between them is skipped.
---@param src string
---@return table<string, string[]>
local function interfaces(src)
  local out, fields = {}, nil
  for line in vim.gsplit(src, "\n", { plain = true }) do
    local class = line:match("^%-%-%-@class%s+([%w_.]+)")
    if class then
      fields = class:match("^lookout%..*Module$") and {} or nil
      out[class] = fields
    elseif not vim.startswith(line, "---") then
      fields = nil
    elseif fields then
      fields[#fields + 1] = line:match("^%-%-%-@field%s+([%w_]+)")
    end
  end
  return out
end

describe("the module interfaces of lua/lookout/types", function()
  local declared = {}
  for _, rel in ipairs(source.files("types")) do
    declared = vim.tbl_extend("error", declared, interfaces(source.read(rel)))
  end

  it("reads a class's fields to the end of its comment block, prose between them skipped", function()
    eq({ ["lookout.AModule"] = { "one", "two" }, ["lookout.x.BModule"] = {} }, interfaces(table.concat({
      "---@class lookout.AModule",
      "---@field one fun()",
      "---what two does",
      "---@field two fun(): string   and why",
      "",
      "---@field stray integer",
      "---@class lookout.Plain",
      "---@field not_a_module integer",
      "---@class lookout.x.BModule",
    }, "\n")))
  end)

  it("are each of a module this spec names", function()
    eq(sorted(vim.tbl_keys(MODULES)), sorted(vim.tbl_keys(declared)))
  end)

  for class, name in vim.spairs(MODULES) do
    it(class .. " declares what " .. name .. " exports", function()
      eq(sorted(vim.tbl_keys(require(name))), sorted(declared[class] or {}))
    end)
  end
end)
