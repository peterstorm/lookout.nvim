-- core/review_span: what a review's diffs run between, and the need every read of it names (AD-22). Pure. The
-- only constructors of a lookout.ReviewSpan.
--
--   of_pr       a PR's, from the merge base of its base and head, which git is asked for first
--   of_target   any other target's: a commit from its parent, a catch-up from where it starts, a branch from its
--               merge base to the working tree
--   of_commit   one commit's own diff from its first parent: a narrowed view's
--   of_reviewed a PR's from the head last reviewed: the interdiff's
--
-- A root commit has no parent, so its diff runs from the empty tree.

local need = require("lookout.core.object_need")
local result = require("lookout.core.result")
local target_core = require("lookout.core.target")

local M = {}

---The empty tree's object id per hash length.
local EMPTY_TREE = {
  [40] = "4b825dc642cb6eb9a060e54bf8d69288fbee4904",
  [64] = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321",
}

---The empty tree in the repository `sha` is of.
---@param sha lookout.Sha
---@return lookout.Sha
function M.empty_tree(sha)
  return EMPTY_TREE[#sha]
end

---@param wanted lookout.Result<lookout.ObjectNeed>
---@param base lookout.Sha
---@param head lookout.Sha
---@return lookout.Result<lookout.CommitsReviewSpan>
local function commits(wanted, base, head)
  return wanted.ok and result.ok({ kind = "commits", need = wanted.value, base = base, head = head }) or wanted
end

---@param pr lookout.PrCore
---@param merge_base lookout.Sha
---@return lookout.CommitsReviewSpan
function M.of_pr(pr, merge_base)
  return { kind = "commits", need = need.pr(pr.number), base = merge_base, head = pr.head_oid }
end

---@param target lookout.CommitTarget | lookout.SinceLastLookTarget | lookout.BranchTarget
---@return lookout.Result<lookout.ReviewSpan>
function M.of_target(target)
  local sides = target_core.side_commits(target)
  if sides.kind == "worktree" then
    local wanted = need.oids({ sides.base })
    return wanted.ok and result.ok({ kind = "worktree", need = wanted.value, base = sides.base, root = target.root }) or wanted
  elseif sides.kind == "root" then
    return commits(need.oids({ sides.head }), M.empty_tree(sides.head), sides.head)
  end
  return commits(need.oids({ sides.head, sides.base }), sides.base, sides.head)
end

---@param sha lookout.Sha
---@param parent lookout.Sha?   its first; nil for a root commit
---@param pr lookout.PrCore?    the PR it is one of
---@return lookout.Result<lookout.CommitsReviewSpan>
function M.of_commit(sha, parent, pr)
  local shas = parent and { sha, parent } or { sha }
  return commits(pr and need.pr_oids(pr.number, shas) or need.oids(shas), parent or M.empty_tree(sha), sha)
end

---@param pr lookout.PrCore
---@param head lookout.Sha   the head last reviewed
---@return lookout.Result<lookout.CommitsReviewSpan>
function M.of_reviewed(pr, head)
  return commits(need.pr_oids(pr.number, { head }), head, pr.head_oid)
end

return M
