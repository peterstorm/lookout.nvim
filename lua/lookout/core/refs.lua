-- core/refs: the names of the refs lookout keeps for pull requests and commits (AD-14). Pure.
--
--   refs/lookout/pr/<repo>/<n>        the PR's head as fetched
--   refs/lookout/base/<repo>/<n>      the base fetched with it
--   refs/lookout/reviewed/<repo>/<n>  its last-reviewed head (ADR-0020)
--   refs/lookout/checkout/<repo>/<n>  the last head of the PR its private checkout was seen at (FR-106)
--   refs/lookout/rescued/<repo>/<n>   the user's commits of a private checkout that is being made again (FR-106)
--   refs/lookout/commit/<oid>         one object fetched by id
--
-- A PR number names a PR only within its GitHub repository, and the worktrees of one clone, which share its
-- refs, may each choose another repository (`repos`, ADR-0032). So a PR's refs carry the repository, and
-- `parse` answers nothing for another repository's: whoever prunes leaves them alone. A commit is the same
-- object in all of them. refs/lookout/last-look/<branch> is core/history's: a branch is the clone's own.

local repo_core = require("lookout.core.repo")

local M = {}

local ROOT = "refs/lookout/"

---What every rescued ref starts with. Such a ref is a stopgap: a commit only it holds is on no ref of the user's.
M.RESCUED = ROOT .. "rescued/"

---@alias lookout.PrRefFamily "pr" | "base" | "reviewed" | "checkout" | "rescued"

---@type table<lookout.PrRefFamily, true>
local FAMILIES = { pr = true, base = true, reviewed = true, checkout = true, rescued = true }

---The PR refs of one GitHub repository.
---@class lookout.PrRefs
---@field pr fun(n: integer): string
---@field base fun(n: integer): string
---@field reviewed fun(n: integer): string
---@field checkout fun(n: integer): string
---@field rescued fun(n: integer): string
---@field pr_prefix string   what every `pr` ref of the repository starts with
---@field parse fun(ref: string): { family: lookout.PrRefFamily, pr: integer }?   nil: no PR ref of this repository

---@param oid lookout.Sha
---@return string
function M.commit(oid)
  return ROOT .. "commit/" .. oid
end

---The oid a commit ref is named by, or nil for any other ref.
---@param ref string
---@return lookout.Sha?
function M.commit_oid(ref)
  return ref:match("^" .. ROOT .. "commit/(%x+)$")
end

---@param repo lookout.GitHubRepo
---@return lookout.PrRefs
function M.of(repo)
  -- git refuses ".." in a ref name; the key's hash keeps the repositories apart all the same
  local key = repo_core.repo_key(repo):gsub("%.%.+", "_")
  ---@param name lookout.PrRefFamily
  ---@return fun(n: integer): string
  local function family(name)
    return function(n)
      return ("%s%s/%s/%d"):format(ROOT, name, key, n)
    end
  end
  return {
    pr = family("pr"),
    base = family("base"),
    reviewed = family("reviewed"),
    checkout = family("checkout"),
    rescued = family("rescued"),
    pr_prefix = ("%spr/%s/"):format(ROOT, key),
    parse = function(ref)
      local name, of, n = ref:match("^" .. ROOT .. "(%l+)/([^/]+)/([1-9]%d*)$")
      return of == key and FAMILIES[name] and { family = name, pr = tonumber(n) } or nil
    end,
  }
end

return M
