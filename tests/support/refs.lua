-- The names of lookout's PR refs, spelled out here so a spec states what it expects instead of asking the module
-- under test (tests/core/refs_spec.lua pins core/refs itself).
--
--   local REFS = require("support.refs").of("lookout/demo")   -- or a lookout.GitHubRepo
--   REFS.pr(142)                                              -- refs/lookout/pr/github.com_lookout_demo-<hash8>/142
--
-- The key is worked out at each call, so a spec that unloads lookout between cases may keep the table.

local M = {}

---@param repo string|lookout.GitHubRepo   a string: "<owner>/<name>" on github.com
---@return { pr: fun(n: integer): string, base: fun(n: integer): string, reviewed: fun(n: integer): string, checkout: fun(n: integer): string, rescued: fun(n: integer): string }
function M.of(repo)
  if type(repo) == "string" then
    local owner, name = repo:match("^([^/]+)/([^/]+)$")
    repo = { host = "github.com", owner = owner, name = name }
  end
  local refs = {}
  for _, family in ipairs({ "pr", "base", "reviewed", "checkout", "rescued" }) do
    refs[family] = function(n)
      return ("refs/lookout/%s/%s/%d"):format(family, require("lookout.core.repo").repo_key(repo), n)
    end
  end
  return refs
end

return M
