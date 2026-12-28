-- orchestrator/checkouts: private detached worktrees, <common>/lookout/worktrees/<repo-key>-<n> (AD-14,
-- FR-106). Types: lookout.Checkouts, lookout.CheckoutsPorts (types/review.lua, CT-5).
--
--   create(pr, head)      the PR's checkout as { root }: added detached at `head` when the PR has none;
--                         an existing one is answered as it stands, whatever its head, so its edits and
--                         commits are never touched (Review shows the divergence). One git still lists
--                         though its directory is gone is removed and added again. Review runs it as the
--                         read inside objects:read_objects(need.pr(n), ...), so a failure is answered as
--                         is: object_missing reaches the refetch, worktree_failed the user. Commits of the
--                         user's that such a gone one stood on are not lost: the new one stands there
--                         (see rescued, below).
--   cleanup_closed(open)  on refreshed: each checkout of a PR not in `open` is removed when that loses
--                         nothing, and kept when it has uncommitted changes, files git ignores (a `.env`),
--                         a file with unsaved edits in this Neovim (`:w` could not write it any more) or
--                         commits of the user's (below);
--                         `kept` lists it, for the health check. One whose directory is gone holds no
--                         change, so only its commits are asked for. One whose PR an open review tab pins
--                         (objects:pinned) is skipped: the tab's buffers live there. The caller passes the
--                         PRs its index holds open.
--   release(n)            Review:close, after unpin: the same removal for one PR, when the Session's last
--                         good index does not hold n open and no other tab pins it. Before any index
--                         (or while none is good) nothing is known closed and nothing is removed.
--   kept()                the checkouts of closed PRs the last cleanup or release kept, by directory,
--                         each with what removing it would lose. One leaves the list when it is removed
--                         or its PR is open again; a failed probe or removal leaves its entry as it was.
--
-- A checkout is removed only through git worktree remove, which refuses one with changes, but neither one with
-- ignored files, which it deletes, nor one whose detached HEAD is all that holds its commits: git would drop
-- them. So a checkout stays while it holds ignored files, or its HEAD reaches a commit that no branch, tag,
-- remote-tracking or lookout ref does (git.on_a_ref). The PR's own
-- commits must not count as the user's, though prune deletes the PR's refs once it closes and a squash merge
-- leaves them on no branch: the checkout ref (core/refs) holds the last head of the PR its checkout was seen
-- at (by create, and by each cleanup while the PR is open), and goes with the checkout. Without it (its
-- write failed) the checkout stays: the safe side.
--
-- Git adds no worktree where it still lists a gone one, so create has it drop that entry first, and with it the
-- only hold on such commits. The rescued ref (core/refs) holds them from before that until the new checkout
-- stands on them: an add that fails, or a Neovim that dies, loses none, and the next create goes on from there.
-- The failure's answer names the commit and the ref. While the ref cannot be written, nothing is dropped.
--
-- A capped index (max_prs) holds some open PRs out: their checkouts are removed the same way once no tab
-- pins them, and :Review worktree adds them again.
--
-- Failures of cleanup_closed and release are work no user action waits on: each is passed to `background`
-- here, every one of them, and the first is answered, so callers can sequence on it and never notify it
-- again. Those of the checkout ref, in any operation, and of letting the rescued ref go are passed on and change
-- no answer. create's other failures are a user action's: answered, never passed to `background`.
--
-- One operation runs at a time, in call order, so a create never races a removal of the same
-- directory. The repository's other worktrees have Checkouts over the same directories, and take turns with this
-- one (`ports.turns`). Each is an effect flow: no tab owns it and it draws nothing. create's staleness is that of
-- Review's view flow awaiting it (tests/matrix/stale_work_spec.lua); no flow awaits cleanup_closed or
-- release. A defect in one is logged with its traceback, answered as local_failed{op = "checkouts.<op>"} and surfaces
-- (async.answering), a raise in its caller's callback surfaces, and the next operation runs either way.

local async = require("lookout.async")
local index_machine = require("lookout.core.index_machine")
local path = require("lookout.core.path")
local refs_core = require("lookout.core.refs")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")

local M = {}

---One private checkout of this repository.
---@class lookout.checkouts.Checkout
---@field pr integer
---@field dir string
---@field head lookout.Sha?  nil: no commit checked out
---@field gone boolean  git lists it, but its directory is gone from the disk

-- Pure ----------------------------------------------------------------------------------------------

---What a checkout that is not clean is kept as.
---@type table<lookout.WorktreeState, "uncommitted" | "ignored">
local KEPT_AS = { changed = "uncommitted", ignored = "ignored" }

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
      found[#found + 1] = { pr = tonumber(n), dir = e.dir, head = e.head, gone = e.prunable }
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

---A closed PR's checkout's kept entry after an attempt to remove it: what the attempt found it would lose,
---none when removed, and as it was (`prior`) when a probe or the removal failed.
---@param done lookout.Result<lookout.KeptCheckout?>
---@param prior lookout.KeptCheckout?
---@return lookout.KeptCheckout?
local function kept_after(done, prior)
  if not done.ok then
    return prior
  end
  return done.value
end

---The heads of the PRs the last good index holds open; nil while there is none (nothing is known closed).
---@param state lookout.IndexState
---@return table<integer, lookout.Sha>?
local function open_heads(state)
  local index = index_machine.good_index(state)
  if not index then
    return nil
  end
  local open = {}
  for _, pr in ipairs(index.prs) do
    open[pr.number] = pr.head_oid
  end
  return open
end

-- Shell ---------------------------------------------------------------------------------------------

---@param session lookout.Session
---@param ports lookout.CheckoutsPorts
---@return lookout.Checkouts
function M.new(session, ports)
  local git, background = ports.git, ports.background
  local kept = {} ---@type table<string, lookout.KeptCheckout>  closed PRs' checkouts not removed, by directory

  ---Runs `body` as a flow once every earlier operation answered, and answers what it returns.
  ---@generic T
  ---@param op "create" | "cleanup_closed" | "release"
  ---@param body fun(): lookout.Result<T>
  ---@param cb lookout.Callback<T>
  local function serially(op, body, cb)
    ports.turns(function(done)
      local answer, on_error = async.answering(function(r)
        done() -- before `cb`: a raise there must not stop the queue
        cb(r)
      end, "checkouts." .. op, function(line)
        ports.log(line) -- wrapped: the LogPort is a callable table, and answering takes a function
      end)
      async.effect(function()
        answer(body())
      end, on_error)
    end)
  end

  ---Inside a flow: this repository's private checkouts.
  ---@return lookout.Result<lookout.checkouts.Checkout[]>
  local function list()
    local entries = async.await(git.worktree_list)
    return entries.ok and result.ok(private_checkouts(dir_prefix(session:facts()), entries.value)) or entries
  end

  ---A background failure: passed on, then answered.
  ---@param r lookout.Err
  ---@return lookout.Err
  local function noticed(r)
    background(r.error)
    return r
  end

  ---The names of the chosen repository's refs.
  ---@return lookout.PrRefs
  local function refs()
    return refs_core.of(session:facts().github.repo)
  end

  ---Inside a flow.
  ---@param ref string
  ---@return lookout.Result<lookout.Sha?>
  local function read_ref(ref)
    return async.await(function(answer)
      git.read_ref(ref, answer)
    end)
  end

  ---Inside a flow: `ref` moved to `to`, or deleted for nil. Answers whether it is there now: not when another
  ---process moved it meanwhile.
  ---@param ref string
  ---@param to lookout.Sha?
  ---@return lookout.Result<boolean>
  local function move_ref(ref, to)
    local current = read_ref(ref)
    if not current.ok then
      return current
    elseif current.value == to then
      return result.ok(true)
    elseif not to then
      local deleted = async.await(function(answer)
        git.delete_ref(ref, current.value, answer)
      end)
      return deleted.ok and result.ok(true) or deleted
    end
    local done = async.await(function(answer)
      git.update_ref(ref, to, current.value, answer)
    end)
    if not done.ok then
      return done
    end
    local update = done.value ---@type lookout.RefUpdate
    return result.ok(update.moved or update.now == to)
  end

  ---Inside a flow: PR `n`'s checkout ref moved to `head`, or deleted for nil. It is only the memory of what
  ---the checkout stood at, so a failure is passed on and changes no answer.
  ---@param n integer
  ---@param head lookout.Sha?
  local function remember(n, head)
    local done = move_ref(refs().checkout(n), head)
    if not done.ok then
      noticed(done)
    end
  end

  ---Inside a flow: `c`'s checkout ref moved to the PR's `head` when `c` stands there: whatever led to it, its
  ---commits are the PR's now (the user pushed theirs, or reset to a newer head).
  ---@param c lookout.checkouts.Checkout
  ---@param head lookout.Sha?
  local function remember_at(c, head)
    if head and c.head == head then
      remember(c.pr, head)
    end
  end

  ---Inside a flow: whether `oid`, a checkout's HEAD or a rescued commit, reaches commits no other ref holds. None,
  ---or one git no longer has, does not.
  ---@param oid lookout.Sha?
  ---@return lookout.Result<boolean>
  local function holds_commits(oid)
    if not oid then
      return result.ok(false)
    end
    local held = async.await(function(answer)
      git.on_a_ref(oid, answer)
    end)
    if not held.ok then
      return held.error.kind == "object_missing" and result.ok(false) or held
    end
    return result.ok(not held.value)
  end

  ---Inside a flow: the checkout at `dir` removed; git refuses one that is not clean.
  ---@param dir string
  ---@return lookout.Result<nil>
  local function remove(dir)
    return async.await(function(answer)
      git.worktree_remove(dir, answer)
    end)
  end

  ---Inside a flow: `c` removed, unless that would lose something: then what. A gone one is not asked for
  ---changes: git status fails in a missing directory.
  ---@param c lookout.checkouts.Checkout
  ---@return lookout.Result<lookout.KeptCheckout?>
  local function remove_unless_lossy(c)
    if not c.gone then
      local state = async.await(function(answer)
        git.worktree_state(c.dir, answer)
      end)
      if not state.ok then
        return state
      elseif state.value ~= "clean" then
        return result.ok({ kind = KEPT_AS[state.value], dir = c.dir })
      end
    end
    local commits = holds_commits(c.head)
    if not commits.ok then
      return commits
    elseif commits.value then
      return result.ok({ kind = "commits", dir = c.dir, head = c.head })
    end
    if not c.gone and ports.unsaved_under(c.dir) then -- last: the user may have typed while git was looking
      return result.ok({ kind = "unsaved", dir = c.dir })
    end
    local removed = remove(c.dir)
    if removed.ok then
      remember(c.pr, nil)
    end
    return removed
  end

  ---Inside a flow: the user's commits a new checkout of PR `n` must stand on, held by nothing but `gone`, git's
  ---entry of the one before it, or by the rescued ref of an attempt that failed; nil: there are none.
  ---@param n integer
  ---@param gone lookout.checkouts.Checkout?
  ---@return lookout.Result<lookout.Sha?>
  local function commits_to_keep(n, gone)
    local last = holds_commits(gone and gone.head)
    if not last.ok then
      return last
    elseif gone and last.value then
      return result.ok(gone.head)
    end
    local rescued = read_ref(refs().rescued(n))
    if not rescued.ok then
      return rescued
    end
    local alone = holds_commits(rescued.value)
    if not alone.ok then
      return alone
    end
    return result.ok(alone.value and rescued.value or nil)
  end

  ---Inside a flow: PR `n`'s rescued ref dropped, its commits held by a checkout that stands on them. Left behind, it
  ---would start a later checkout at commits the PR has moved past.
  ---@param n integer
  local function drop_rescued(n)
    local let_go = move_ref(refs().rescued(n), nil)
    if not let_go.ok then
      noticed(let_go)
    end
  end

  ---Inside a flow: git's entry of the gone checkout `c` dropped, the user's commits `mine` held by the rescued ref
  ---first.
  ---@param c lookout.checkouts.Checkout
  ---@param mine lookout.Sha?
  ---@return lookout.Result<nil>
  local function drop_gone(c, mine)
    if mine then
      local ref = refs().rescued(c.pr)
      local held = move_ref(ref, mine)
      if not held.ok then
        return held
      elseif not held.value then
        return result.err({ kind = "local_failed", op = "checkouts.create", detail = "another process moved " .. ref })
      end
    end
    return remove(c.dir)
  end

  ---Why PR `n`'s checkout could not be made, and where the user's commits `mine` are meanwhile.
  ---@param n integer
  ---@param failed lookout.Err
  ---@param mine lookout.Sha
  ---@return lookout.Err
  local function failed_with(n, failed, mine)
    local detail = failed.error.kind == "worktree_failed" and failed.error.detail or result.reason(failed.error)
    return result.err({
      kind = "worktree_failed",
      detail = ("%s; your commits up to %s are safe on %s, and :Review worktree goes on from them"):format(detail, mine, refs().rescued(n)),
    })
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
        remember_at(existing, head)
        local rescued = read_ref(refs().rescued(n))
        if not rescued.ok then
          noticed(rescued)
        elseif rescued.value and rescued.value == existing.head then
          drop_rescued(n) -- an add that failed (a post-checkout hook) can leave its checkout made
        end
        return result.ok({ root = existing.dir })
      end
      local kept_commits = commits_to_keep(n, existing)
      if not kept_commits.ok then
        return kept_commits
      end
      local mine = kept_commits.value
      if existing then
        local dropped = drop_gone(existing, mine)
        if not dropped.ok then
          return dropped
        end
      end
      local made = { pr = n, dir = dir_prefix(session:facts()) .. n, head = mine or head, gone = false }
      local added = async.await(function(answer)
        git.worktree_add(made.dir, made.head, answer)
      end)
      if not added.ok then
        return mine and failed_with(n, added, mine) or added
      end
      remember_at(made, head)
      if mine then
        drop_rescued(n)
      end
      return result.ok({ root = made.dir })
    end, cb)
  end

  function checkouts:cleanup_closed(open, cb)
    serially("cleanup_closed", function()
      local found = list()
      if not found.ok then
        return noticed(found)
      end
      local objects, heads = session:objects(), open_heads(session:index_state()) or {}
      local now_kept, first = {}, nil ---@type table<string, lookout.KeptCheckout>, lookout.Err?
      for _, c in ipairs(found.value) do
        if open[c.pr] then
          remember_at(c, heads[c.pr])
        elseif objects:pinned(c.pr) then
          now_kept[c.dir] = kept[c.dir]
        else
          local done = remove_unless_lossy(c)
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
      local open = open_heads(session:index_state())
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
      local done = remove_unless_lossy(c)
      kept[c.dir] = kept_after(done, kept[c.dir])
      return done.ok and result.ok(nil) or noticed(done)
    end, cb)
  end

  function checkouts:kept()
    local listed = vim.tbl_values(kept)
    table.sort(listed, function(a, b)
      return a.dir < b.dir
    end)
    return listed
  end

  return checkouts
end

return M
