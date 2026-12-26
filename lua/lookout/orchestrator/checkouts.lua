-- orchestrator/checkouts: private detached worktrees, <common>/lookout/worktrees/<repo-key>-<n> (AD-14,
-- FR-106). Types: lookout.Checkouts, lookout.CheckoutsPorts (types/review.lua, CT-5).
--
--   create(pr, head)      the PR's checkout as { root }: added detached at `head` when the PR has none;
--                         an existing one is answered as it stands, whatever its head, so its edits and
--                         commits are never touched (Review shows the divergence). One git still lists
--                         though its directory is gone is removed and added again. Review runs it as the
--                         read inside objects:read_objects(need.pr(n), ...), so a failure is answered as
--                         is: object_missing reaches the refetch, worktree_failed the user.
--   cleanup_closed(open)  on refreshed: each checkout of a PR not in `open` is removed when clean and kept
--                         when it has uncommitted changes (kept_dirty lists it, for the health check).
--                         One whose directory is gone holds no change, so it is removed unasked. One
--                         whose PR an open review tab pins (objects:pinned) is skipped: the tab's
--                         buffers live there. The caller passes the PRs its index holds open.
--   release(n)            Review:close, after unpin: the same removal for one PR, when the Session's last
--                         good index does not hold n open and no other tab pins it. Before any index
--                         (or while none is good) nothing is known closed and nothing is removed.
--   kept_dirty()          the checkouts of closed PRs the last cleanup or release kept, sorted. One
--                         leaves the list when it is removed or its PR is open again; a failed probe
--                         or removal leaves its entry as it was.
-- A checkout is removed only through git worktree remove, which refuses one that is not clean. A
-- capped index (max_prs) holds some open PRs out: their clean checkouts are removed once no tab pins
-- them, losing nothing, and :Review worktree adds them again.
--
-- Failures of cleanup_closed and release are work no user action waits on: each is passed to
-- `background` here, every one of them, and the first is answered, so callers can sequence on it and
-- never notify it again. create's failures are a user action's: answered, never passed to `background`.
--
-- One operation runs at a time, in call order, so a create never races a removal of the same
-- directory. Each is an effect flow: no tab owns it and it draws nothing. create's staleness is that of
-- Review's view flow awaiting it (tests/matrix/stale_work_spec.lua); no flow awaits cleanup_closed or
-- release. A defect in one is answered as local_failed{op = "checkouts.<op>"} and surfaces
-- (async.answering), a raise in its caller's callback surfaces, and the next operation runs either way.

local async = require("lookout.async")
local index_machine = require("lookout.core.index_machine")
local path = require("lookout.core.path")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")

local M = {}

---One private checkout of this repository.
---@class lookout.checkouts.Checkout
---@field pr integer
---@field dir string
---@field gone boolean  git lists it, but its directory is gone from the disk

-- Pure ----------------------------------------------------------------------------------------------

---`pr` as a PR number, or a raise naming the caller's defect.
---@param pr unknown
---@return integer
local function pr_number(pr)
  local n = type(pr) == "number" and path.pr_number(pr) or nil
  if not (n and n.ok) then
    error("checkouts: not a PR number: " .. vim.inspect(pr), 3)
  end
  return n.value
end

---What every private checkout directory of the chosen repository starts with; the PR number follows.
---@param facts lookout.RepoFacts
---@return string
local function dir_prefix(facts)
  return ("%s/lookout/worktrees/%s-"):format(facts.common_dir, repo.repo_key(facts.github.repo))
end

---This repository's private checkouts among git's worktrees, in PR order.
---@param prefix string
---@param entries lookout.WorktreeEntry[]
---@return lookout.checkouts.Checkout[]
local function private_checkouts(prefix, entries)
  local found = {}
  for _, e in ipairs(entries) do
    local n = vim.startswith(e.dir, prefix) and e.dir:sub(#prefix + 1):match("^[1-9]%d*$")
    if n then
      found[#found + 1] = { pr = tonumber(n), dir = e.dir, gone = e.prunable }
    end
  end
  table.sort(found, function(a, b)
    return a.pr < b.pr
  end)
  return found
end

---PR `n`'s checkout among `checkouts`, if it has one.
---@param checkouts lookout.checkouts.Checkout[]
---@param n integer
---@return lookout.checkouts.Checkout?
local function checkout_of(checkouts, n)
  return vim.iter(checkouts):find(function(c)
    return c.pr == n
  end)
end

---A closed PR's checkout's kept-dirty entry after an attempt to remove it: listed when found dirty,
---delisted when removed, and as it was (`prior`) when the probe or the removal failed.
---@param done lookout.Result<"removed"|"dirty">
---@param prior true?
---@return true?
local function kept_after(done, prior)
  if not done.ok then
    return prior
  end
  return done.value == "dirty" or nil
end

---The PRs the last good index holds open; nil while there is none (nothing is known closed).
---@param state lookout.IndexState
---@return table<integer, true>?
local function index_open(state)
  local index = index_machine.good_index(state)
  if not index then
    return nil
  end
  local open = {}
  for _, pr in ipairs(index.prs) do
    open[pr.number] = true
  end
  return open
end

-- Shell ---------------------------------------------------------------------------------------------

---@param session lookout.Session
---@param ports lookout.CheckoutsPorts
---@return lookout.Checkouts
function M.new(session, ports)
  local git, background = ports.git, ports.background
  local kept = {} ---@type table<string, true>  directories of closed PRs' checkouts kept dirty
  local busy = false
  local waiting = {} ---@type fun()[]  operations called while one ran, in call order

  ---Runs `body` as a flow once every earlier operation answered, and answers what it returns.
  ---@generic T
  ---@param op "create" | "cleanup_closed" | "release"
  ---@param body fun(): lookout.Result<T>
  ---@param cb lookout.Callback<T>
  local function serially(op, body, cb)
    local function start()
      local answer, on_error = async.answering(function(r)
        local next_op = table.remove(waiting, 1) -- before `cb`: a raise there must not stop the queue
        if next_op then
          next_op()
        else
          busy = false
        end
        cb(r)
      end, "checkouts." .. op)
      async.effect(function()
        answer(body())
      end, on_error)
    end
    if busy then
      waiting[#waiting + 1] = start
    else
      busy = true
      start()
    end
  end

  ---Inside a flow: this repository's private checkouts.
  ---@return lookout.Result<lookout.checkouts.Checkout[]>
  local function list()
    local entries = async.await(git.worktree_list)
    return entries.ok and result.ok(private_checkouts(dir_prefix(session:facts()), entries.value)) or entries
  end

  ---Inside a flow: the checkout at `dir` removed; git refuses one that is not clean.
  ---@param dir string
  ---@return lookout.Result<"removed">
  local function remove(dir)
    local removed = async.await(function(answer)
      git.worktree_remove(dir, answer)
    end)
    return removed.ok and result.ok("removed") or removed
  end

  ---Inside a flow: `c` removed when clean; "dirty" when it has uncommitted changes. A gone one is not asked:
  ---git status fails in a missing directory.
  ---@param c lookout.checkouts.Checkout
  ---@return lookout.Result<"removed"|"dirty">
  local function remove_if_clean(c)
    if c.gone then
      return remove(c.dir)
    end
    local clean = async.await(function(answer)
      git.is_clean(c.dir, answer)
    end)
    if not clean.ok then
      return clean
    end
    return clean.value and remove(c.dir) or result.ok("dirty")
  end

  ---A background failure: passed on, then answered.
  ---@param r lookout.Err
  ---@return lookout.Err
  local function noticed(r)
    background(r.error)
    return r
  end

  local checkouts = {} ---@type lookout.Checkouts

  function checkouts:create(pr, head, cb)
    local n = pr_number(pr)
    serially("create", function()
      local found = list()
      if not found.ok then
        return found
      end
      local existing = checkout_of(found.value, n)
      if existing and not existing.gone then
        return result.ok({ root = existing.dir })
      elseif existing then
        local removed = remove(existing.dir) -- git adds none where it still lists one
        if not removed.ok then
          return removed
        end
      end
      local dir = dir_prefix(session:facts()) .. n
      local added = async.await(function(answer)
        git.worktree_add(dir, head, answer)
      end)
      return added.ok and result.ok({ root = dir }) or added
    end, cb)
  end

  function checkouts:cleanup_closed(open, cb)
    serially("cleanup_closed", function()
      local found = list()
      if not found.ok then
        return noticed(found)
      end
      local closed = vim.tbl_filter(function(c)
        return not open[c.pr]
      end, found.value)
      local objects = session:objects()
      local now_kept, first = {}, nil ---@type table<string, true>, lookout.Err?
      for _, c in ipairs(closed) do
        if objects:pinned(c.pr) then
          now_kept[c.dir] = kept[c.dir]
        else
          local done = remove_if_clean(c)
          now_kept[c.dir] = kept_after(done, kept[c.dir])
          if not done.ok then
            first = first or done
            noticed(done)
          end
        end
      end
      kept = now_kept
      return first or result.ok(nil)
    end, cb)
  end

  function checkouts:release(pr, cb)
    local n = pr_number(pr)
    serially("release", function()
      local open = index_open(session:index_state())
      if not open or open[n] or session:objects():pinned(n) then
        return result.ok(nil)
      end
      local found = list()
      if not found.ok then
        return noticed(found)
      end
      local c = checkout_of(found.value, n)
      if not c then
        return result.ok(nil)
      end
      local done = remove_if_clean(c)
      kept[c.dir] = kept_after(done, kept[c.dir])
      return done.ok and result.ok(nil) or noticed(done)
    end, cb)
  end

  function checkouts:kept_dirty()
    local dirs = vim.tbl_keys(kept)
    table.sort(dirs)
    return dirs
  end

  return checkouts
end

return M
