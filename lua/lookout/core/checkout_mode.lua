-- core/checkout_mode: which checkout an open PR is reviewed in (FR-039, FR-040). Pure: the reads, and the count of
-- commits apart, are orchestrator/review_checkout's.
--
--   private  lookout's own, made by :Review worktree: git must list it with a HEAD, for one it does not know of has
--            no files to review.
--   users    the user's, when HEAD is on the PR's branch. For a PR from another repository that branch may only have
--            the same name, so `mode` takes it only when it holds every commit of the PR.
-- With neither, the review is of the PR's objects: the snapshot.

local result = require("lookout.core.result")

local M = {}

---A checkout that may hold the PR's head: `at` is the commit it is at.
---@class lookout.checkout_mode.Checkout
---@field owner lookout.CheckoutOwner
---@field root string
---@field at lookout.Sha

---The PR's private checkout, when the target is reviewed there.
---@param target lookout.ReviewTarget
---@return string?
function M.private_root(target)
  local mode = target.kind == "open_pr" and target.mode
  return mode and mode.kind == "checked_out" and mode.owner == "private" and mode.root or nil
end

---@param worktrees lookout.WorktreeEntry[]   as git lists them
---@param root string
---@return lookout.Result<lookout.checkout_mode.Checkout>
function M.private(worktrees, root)
  local listed = vim.iter(worktrees):find(function(w)
    return w.dir == root
  end)
  if not (listed and listed.head) then
    local detail = ("git lists no commit checked out at %s; :Review worktree makes the checkout again"):format(root)
    return result.err({ kind = "worktree_failed", detail = detail })
  end
  return result.ok({ owner = "private", root = root, at = listed.head })
end

---@param facts lookout.GitFacts
---@param pr lookout.PrCore
---@return lookout.checkout_mode.Checkout?   nil: HEAD is not on a branch of the PR's name
function M.users(facts, pr)
  local head = facts.head
  if head.kind == "branch" and head.name == pr.head_ref then
    return { owner = "user", root = facts.toplevel, at = head.oid }
  end
  return nil
end

---@param pr lookout.PrCore
---@param checkout lookout.checkout_mode.Checkout
---@param apart { local_only: integer, pr_only: integer }   commits only the checkout has, and only the PR
---@return lookout.PrMode
function M.mode(pr, checkout, apart)
  if checkout.owner == "user" and pr.cross_repository and apart.pr_only > 0 then
    return { kind = "snapshot" }
  end
  return {
    kind = "checked_out",
    owner = checkout.owner,
    root = checkout.root,
    local_only = apart.local_only,
    pr_only = apart.pr_only,
  }
end

return M
