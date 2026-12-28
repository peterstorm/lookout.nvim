-- orchestrator/review_checkout: the checkout an open PR is reviewed in, read from git (FR-039, FR-040). Which one it is
-- is core/checkout_mode's rule. Review calls these in its own flows: each awaits, answers a Result, and says nothing.
--
--   of(target, private_root)  an open PR's target in the checkout that holds its head: lookout's private one at
--                             `private_root`, else the user's, else the snapshot. Any other target as it is.
--   again(target, reviewed)   `target` in the checkout of the target `reviewed` answers. `:Review worktree` may change
--                             that one while git is read; then git is read again.

local async = require("lookout.async")
local checkout_mode = require("lookout.core.checkout_mode")
local need = require("lookout.core.object_need")
local result = require("lookout.core.result")
local target_core = require("lookout.core.target")

local M = {}

---@class lookout.review_checkout.Checkout
---@field of fun(target: lookout.ReviewTarget, private_root: string?): lookout.Result<lookout.ReviewTarget>
---@field again fun(target: lookout.ReviewTarget, reviewed: fun(): lookout.ReviewTarget): lookout.Result<lookout.ReviewTarget>

---@param objects lookout.ObjectStore
---@param git lookout.LocalGitPort
---@return lookout.review_checkout.Checkout
function M.new(objects, git)
  ---The commits `at` and the PR's head do not share.
  ---@param pr lookout.PrCore
  ---@param at lookout.Sha
  ---@return lookout.Result<{ local_only: integer, pr_only: integer }>
  local function commits_apart(pr, at)
    if at == pr.head_oid then
      return result.ok({ local_only = 0, pr_only = 0 })
    end
    local wanted = need.pr_oids(pr.number, { at })
    if not wanted.ok then
      return wanted
    end
    local reads = objects:reads(wanted.value)
    local counts = async.all({
      function(cb)
        reads.rev_list_count(pr.head_oid, at, cb)
      end,
      function(cb)
        reads.rev_list_count(at, pr.head_oid, cb)
      end,
    })
    return result.first_failure(counts) or result.ok({ local_only = counts[1].value, pr_only = counts[2].value })
  end

  ---The checkout that may hold the PR's head; an ok nil for none.
  ---@param pr lookout.PrCore
  ---@param private_root string?
  ---@return lookout.Result<lookout.checkout_mode.Checkout?>
  local function holding(pr, private_root)
    if private_root then
      local list = async.await(git.worktree_list)
      return list.ok and checkout_mode.private(list.value, private_root) or list
    end
    local facts = async.await(git.facts)
    return facts.ok and result.ok(checkout_mode.users(facts.value, pr)) or facts
  end

  local checkout = {}

  function checkout.of(target, private_root)
    if target.kind ~= "open_pr" then
      return result.ok(target)
    end
    local pr = target.pr
    local held = holding(pr, private_root)
    if not held.ok then
      return held
    end
    local mode ---@type lookout.PrMode?
    local there = held.value ---@type lookout.checkout_mode.Checkout?
    if there then
      local apart = commits_apart(pr, there.at)
      if not apart.ok then
        return apart
      end
      mode = checkout_mode.mode(pr, there, apart.value)
    end
    return result.ok(target_core.of_detail({ core = pr, state = { kind = "open" } }, mode))
  end

  function checkout.again(target, reviewed)
    local root = checkout_mode.private_root(reviewed())
    local moded = checkout.of(target, root)
    if root == checkout_mode.private_root(reviewed()) then
      return moded
    end
    return checkout.again(target, reviewed)
  end

  return checkout
end

return M
