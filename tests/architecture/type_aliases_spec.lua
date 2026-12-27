-- The closed vocabularies the core declares as values, checked against the LuaLS aliases of lua/lookout/
-- types that name them. Reading types/*.lua is file I/O, so these checks live here with the other
-- source scans and not in the pure-core specs (round-2 review, s16 architecture-tech-lead-3).

local source = require("architecture.source")

---@param list string[]
---@return string[]
local function sorted(list)
  local out = vim.deepcopy(list)
  table.sort(out)
  return out
end

describe("types/*.lua aliases and the core's closed lists", function()
  it("core/review_keys ACTIONS is the ReviewActionId alias of types/review.lua", function()
    local declared = source.alias_members(source.read("lua/lookout/types/review.lua"), "lookout.ReviewActionId")
    truthy(declared and #declared > 0, "the alias in types/review.lua")
    eq(sorted(declared), sorted(require("lookout.core.review_keys").ACTIONS))
  end)
end)
