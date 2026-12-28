-- core/private_checkouts: where lookout's private checkouts are and which PR each is of (AD-14, FR-106). Pure.
--
--   <common>/lookout/worktrees/<repo>-<n>   PR n's, of the GitHub repository `repo.repo_key` names
--
-- The worktrees of one clone share the common directory and may each choose another repository (`repos`,
-- ADR-0032), so `among` answers one repository's checkouts and leaves the others' alone.

local repo_core = require("lookout.core.repo")

local M = {}

local UNDER = "/lookout/worktrees/"

---One private checkout.
---@class lookout.PrivateCheckout
---@field pr integer
---@field dir string
---@field head lookout.Sha?  nil: no commit checked out
---@field gone boolean  git lists it, but its directory is gone from the disk

---What every private checkout's directory starts with: a repository's name follows.
---@param common string  the git common directory
---@return string
function M.root(common)
  return common .. UNDER
end

---The common directory a private checkout's directory is under; nil for any other directory.
---@param dir string
---@return string?
function M.common_of(dir)
  return dir:match("^(.*)" .. vim.pesc(UNDER) .. "[^/]+$")
end

---@param common string
---@param repo lookout.GitHubRepo
---@return string
local function prefix(common, repo)
  return M.root(common) .. repo_core.repo_key(repo) .. "-"
end

---@param common string
---@param repo lookout.GitHubRepo
---@param pr integer
---@return string
function M.dir(common, repo, pr)
  return prefix(common, repo) .. pr
end

---The private checkouts of `repo` among git's worktrees, in PR order.
---@param common string
---@param repo lookout.GitHubRepo
---@param entries lookout.WorktreeEntry[]
---@return lookout.PrivateCheckout[]
function M.among(common, repo, entries)
  local start, found = prefix(common, repo), {}
  for _, e in ipairs(entries) do
    local n = vim.startswith(e.dir, start) and e.dir:sub(#start + 1):match("^[1-9]%d*$")
    if n then
      found[#found + 1] = { pr = tonumber(n), dir = e.dir, head = e.head, gone = e.prunable }
    end
  end
  table.sort(found, function(a, b)
    return a.pr < b.pr
  end)
  return found
end

return M
