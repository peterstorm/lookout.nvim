-- core/refs: the name of every ref lookout keeps (AD-14), and what the name tells. Pure.
--
--   refs/lookout/pr/<repo>/<n>        the PR's head as fetched
--   refs/lookout/base/<repo>/<n>      the base fetched with it
--   refs/lookout/reviewed/<repo>/<n>  its last-reviewed head (ADR-0020)
--   refs/lookout/checkout/<repo>/<n>  the last head of the PR its private checkout was seen at (FR-106)
--   refs/lookout/rescued/<repo>/<n>   the user's commits of a private checkout that is being made again (FR-106)
--   refs/lookout/commit/<oid>         one object fetched by id
--   refs/lookout/last-look/<branch>   where the last catch-up of a branch ended (FR-062): a branch is the clone's own
--
-- A PR number names a PR only within its GitHub repository, and the worktrees of one clone, which share its
-- refs, may each choose another repository (`repos`, ADR-0032). So a PR's refs carry the repository, and
-- `parse` answers nothing for another repository's: whoever prunes leaves them alone. A commit is the same
-- object in all of them.

local path = require("lookout.core.path")
local repo_core = require("lookout.core.repo")

local M = {}

---What every ref of lookout starts with.
M.ROOT = path.REF_ROOT
local ROOT = M.ROOT

---What every commit ref starts with; its commit's oid is the rest.
M.COMMITS = ROOT .. "commit/"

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
  return M.COMMITS .. oid
end

---The oid a commit ref is named by, or nil for any other ref.
---@param ref string
---@return lookout.Sha?
function M.commit_oid(ref)
  return ref:match("^" .. M.COMMITS .. "(%x+)$")
end

---@param branch string  a branch name, as git answers it
---@return string
function M.last_look(branch)
  assert(type(branch) == "string" and branch ~= "", "last_look needs a branch name")
  return ROOT .. "last-look/" .. branch
end

---Whether a force-push moves what `ref` names, a PR's head or base: a fetch must then force it.
---@param ref string
---@return boolean
function M.is_movable(ref)
  local family = ref:match("^" .. ROOT .. "(%l+)/")
  return family == "pr" or family == "base"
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
