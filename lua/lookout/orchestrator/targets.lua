-- orchestrator/targets: resolves a TargetRequest to its ReviewTarget (AD-25). Types: lookout.Targets,
-- lookout.TargetsPorts and lookout.TargetsModule (types/target.lua, CT-4).
--
--   pr       gh.pr, then core/target.of_detail (the variant follows the PR's state); the PR is pinned
--            before its head and base are fetched (objects:fetch_pr), so no prune between the fetch and
--            the pin can delete them, and unpinned again when the fetch fails. A merged or closed PR
--            also drops its reviewed ref (objects:drop_reviewed; AD-20: only open PRs read it). An
--            unknown PR is gh's pr_not_found. Review unpins the PR when its tab closes.
--   commit   a `short` RevArg resolved by git.resolve_rev before any other use (AD-8), then the commit
--            itself read through objects:reads(need.oids({ sha })), so a commit the repository lacks is
--            fetched by OID once (FR-074). Its message is the subject, then a blank line and the body
--            when it has one. A log that names no commit answers local_failed{op = "review.commit"}.
--   since    the current branch (a catch-up is never of a detached HEAD or an unborn branch) and the
--            start, resolved like a commit's revision, handed to the injected catch_up (History's).
--   default  HEAD and the working-tree root from git.facts, then core/target.choose_default over
--            session.default_branch() and session.open_prs() (FR-021): the branch's open PR resolves
--            as a PR request; the default branch's catch-up goes to catch_up from its last-look point;
--            any other branch, or a detached HEAD, is a branch review; an unborn branch answers
--            local_failed{op = "review.default"} naming it.
--   branch   reached only through the default: the merge base of HEAD's commit and the local default
--            branch's tip (refs/heads/<default branch>, as History's catch-up reads it), read through
--            objects:reads(need.oids({ head, tip })), so a commit the repository lacks is fetched once
--            (FR-074); its files are read from the working-tree root.
--
-- Every expected failure is answered as a lookout.Result; a request outside lookout.TargetRequest is the
-- caller's defect and raises.
--
-- Stale-work exemption (tests/matrix/stale_work_spec.lua): it draws nothing and answers Review, which
-- checks its own token after the await.

local async = require("lookout.async")
local need = require("lookout.core.object_need")
local result = require("lookout.core.result")
local target = require("lookout.core.target")

local M = {}

---@param op string
---@param detail string
---@return lookout.Err
local function local_failed(op, detail)
  return result.err({ kind = "local_failed", op = op, detail = detail })
end

---The branch a catch-up runs on: HEAD's, when HEAD is on a branch with a commit.
---@param head lookout.HeadState
---@return lookout.Result<string>
local function catch_up_branch(head)
  if head.kind == "branch" then
    return result.ok(head.name)
  elseif head.kind == "detached" then
    return local_failed("review.since", ("a catch-up is of a branch, and HEAD is detached at %s"):format(head.oid:sub(1, 7)))
  end
  return local_failed("review.since", ("a catch-up is of a branch with commits, and %s has none yet"):format(head.name))
end

---A commit's whole message: its subject, then a blank line and its body when the body is not blank
---(git's %B without the trailing newline).
---@param c lookout.LogCommit
---@return string
local function message_of(c)
  local body = (c.body:gsub("%s+$", ""))
  return body == "" and c.subject or c.subject .. "\n\n" .. body
end

---@param objects lookout.ObjectStore
---@param ports lookout.TargetsPorts
---@return lookout.Targets
function M.new(objects, ports)
  local gh, git, session, catch_up = ports.gh, ports.git, ports.session, ports.catch_up

  ---A RevArg as the Sha it names: a full one is one; a short one only through git.resolve_rev (AD-8).
  ---@param rev lookout.RevArg
  ---@return lookout.Result<lookout.Sha>
  local function sha_of(rev)
    if rev.kind == "full" then
      return result.ok(rev.sha)
    end
    return async.await(function(answer)
      git.resolve_rev(rev.rev, answer)
    end)
  end

  ---PR n's target, its head and base fetched and the PR pinned.
  ---@param n integer
  ---@param cb lookout.Callback<lookout.ReviewTarget>
  local function resolve_pr(n, cb)
    local detail = async.await(function(answer)
      gh.pr(n, answer)
    end)
    if not detail.ok then
      return cb(detail)
    end
    local t = target.of_detail(detail.value)
    local held = need.pr(n)
    objects:pin(held)
    local steps = {
      function(answer)
        objects:fetch_pr(n, { head = t.pr.head_oid, base = t.pr.base_oid }, answer)
      end,
    }
    if t.kind ~= "open_pr" then
      -- Its failure is the ObjectStore's to notice (logged and passed to background there); the
      -- target stands either way.
      steps[2] = function(answer)
        objects:drop_reviewed(n, answer)
      end
    end
    local fetched = async.all(steps)[1]
    if not fetched.ok then
      objects:unpin(held)
      return cb(fetched)
    end
    cb(result.ok(t))
  end

  ---A branch review of `head` from its merge base with the local `base_branch`, read from `root`.
  ---@param head lookout.CommittedHead
  ---@param base_branch string
  ---@param root string
  ---@param cb lookout.Callback<lookout.ReviewTarget>
  local function resolve_branch(head, base_branch, root, cb)
    local tip = async.await(function(answer)
      git.resolve_rev("refs/heads/" .. base_branch, answer)
    end)
    if not tip.ok then
      return cb(tip)
    end
    local held = need.oids({ head.oid, tip.value })
    if not held.ok then
      return cb(held)
    end
    local merge_base = async.await(function(answer)
      objects:reads(held.value).merge_base(head.oid, tip.value, answer)
    end)
    if not merge_base.ok then
      return cb(merge_base)
    end
    cb(result.ok({ kind = "branch", head = head, base_branch = base_branch, merge_base = merge_base.value, root = root }))
  end

  ---Each DefaultTarget kind's resolution, given the facts it was chosen from.
  ---@type table<string, fun(choice: lookout.DefaultTarget, facts: lookout.GitFacts, cb: lookout.Callback<lookout.ReviewTarget>)>
  local DEFAULT = {
    open_pr = function(choice, _, cb)
      resolve_pr(choice.number, cb)
    end,
    since_last_look = function(choice, _, cb)
      catch_up({ branch = choice.branch }, cb)
    end,
    branch = function(choice, facts, cb)
      resolve_branch(choice.head, choice.base_branch, facts.toplevel, cb)
    end,
    unborn = function(choice, _, cb)
      cb(local_failed("review.default", ("a review is of commits, and %s has none yet"):format(choice.branch)))
    end,
  }

  ---Each request kind's resolution, run inside async.run; each answers `cb` exactly once.
  ---@type table<string, fun(request: lookout.TargetRequest, cb: lookout.Callback<lookout.ReviewTarget>)>
  local RESOLVE = {
    pr = function(request, cb)
      resolve_pr(request.number, cb)
    end,

    commit = function(request, cb)
      local sha = sha_of(request.rev)
      if not sha.ok then
        return cb(sha)
      end
      local held = need.oids({ sha.value })
      if not held.ok then
        return cb(held)
      end
      local log = async.await(function(answer)
        objects:reads(held.value).log(sha.value, { max_count = 1 }, answer)
      end)
      if not log.ok then
        return cb(log)
      end
      local c = log.value[1]
      if not c then
        return cb(local_failed("review.commit", ("git log of %s named no commit"):format(sha.value)))
      end
      cb(result.ok({
        kind = "commit",
        sha = sha.value,
        parent = c.parents[1],
        subject = c.subject,
        message = message_of(c),
        author = c.author,
      }))
    end,

    since = function(request, cb)
      local facts = async.await(git.facts)
      if not facts.ok then
        return cb(facts)
      end
      local branch = catch_up_branch(facts.value.head)
      if not branch.ok then
        return cb(branch)
      end
      local from = request.rev and sha_of(request.rev)
      if from and not from.ok then
        return cb(from)
      end
      catch_up({ branch = branch.value, from = from and from.value }, cb)
    end,

    default = function(_, cb)
      local facts = async.await(git.facts)
      if not facts.ok then
        return cb(facts)
      end
      local choice = target.choose_default(facts.value.head, session.default_branch(), session.open_prs())
      DEFAULT[choice.kind](choice, facts.value, cb)
    end,
  }

  local targets = {}

  function targets:resolve(request, cb)
    local resolve = type(request) == "table" and RESOLVE[request.kind]
    if not resolve then
      error("targets: no resolution for request " .. vim.inspect(request), 2)
    end
    async.run(function()
      resolve(request, cb)
    end)
  end

  return targets
end

return M
