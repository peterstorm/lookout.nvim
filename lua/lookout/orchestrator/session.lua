-- orchestrator/session: one repository's Session (AD-1, AD-13, AD-18, AD-23; FR-008, FR-072, FR-073,
-- FR-076, FR-103). Types: lookout.Session, lookout.SessionPorts, lookout.IndexState (types/overlay.lua,
-- CT-2), lookout.RepoFacts (types/target.lua, CT-4), lookout.LateSessionPorts (shell/ports.lua).
--
-- Session.for_dir(cwd, ports, cb) returns the Session at once and answers it once the repository is
-- chosen: ports.bind_dir(cwd); git facts; core/repo's choice (the `repos` override, else the local remote
-- of origin's fork parent, read with ports.gh_for(origin), else origin); ports.bind_repo(choice); the
-- ObjectStore built over ports.git. Of ports.git the Session itself keeps only the `facts` reader: no
-- object read and no fetch (AD-22), and no shell module (an exempt orchestrator draws nothing). A choice
-- that fails is answered and drives LC-2 (a quiet error switches it off, a loud one fails it, shown
-- through `background`); the next refresh that goes chooses again, so origin is never assumed in the
-- place of a parent that could not be read. choice() answers where the choice stands at any time and
-- never raises: pending until for_dir answers, chosen once a repository is, else failed with the last
-- choice's error (a choice that raised included) until a refresh chooses again. facts() and objects()
-- before a choice are the caller's defect, raised.
--
-- refresh(reason, cb) returns at once. While one runs, every trigger joins it and gets its answer.
-- Otherwise index_machine.decide says: skip (answers the state), gated (a manual trigger answers
-- rate_limited{reset_at} and calls no gh; an automatic one answers the state), or go: reset LC-2 when
-- off, choose the repository if none is chosen, then the open-PR index and the checkout's facts (HEAD
-- moves; the choice is kept), objects:sync_heads of the PRs whose head is new or moved since the last
-- good index (FR-103), the `succeed` transition, objects:prune(index). The index becomes LC-2's only
-- once its changed heads are local: a failed sync leaves the last good index stale, so the next refresh
-- syncs the same heads again. Every refresh that went fires `refreshed` with the state it left, then
-- answers; a refresh answers after it returned, outside a fast event (NFR-001).
--
-- Who shows a failure (AD-13), so callers never show a refresh's answer again: a quiet error nothing
-- (FR-073); a loud one of a manual refresh (or one a manual trigger joined) `notify` at ERROR, every
-- time; of an automatic one `background`, once per kind. The failures sync_heads and prune meet are the
-- ObjectStore's to log and pass to `background`; a defect in the sync_heads flow itself, which it only logs,
-- is shown here like any other failure (object_store.sync_shown). A failed prune leaves the index fresh, and
-- a defect in it is only logged and surfaced.
--
-- The choice and a refresh are effect flows: no tab starts them, and they run to their end. A defect in one
-- is logged with its traceback, answered as local_failed{op} and surfaced (async.answering), so no waiter is
-- left unanswered and no later refresh joins a flight that will never land. A notice, a subscriber or a
-- caller that raises surfaces too, and keeps no other from its answer.

local async = require("lookout.async")
local index_machine = require("lookout.core.index_machine")
local object_store = require("lookout.orchestrator.object_store")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")

local M = {}

---The default branch when no remote-tracking HEAD names one (a repository cloned without it).
local FALLBACK_BRANCH = "main"

-- Pure ----------------------------------------------------------------------------------------------

---The chosen repository's default branch: what the fetch remote's tracking HEAD names, else origin's,
---else FALLBACK_BRANCH.
---@param facts lookout.GitFacts
---@param choice lookout.RepoChoice
---@return string
local function default_branch(facts, choice)
  local remote = choice.fetch.kind == "remote" and choice.fetch.remote or nil
  return remote and facts.remote_heads[remote] or facts.remote_heads.origin or FALLBACK_BRANCH
end

---@param facts lookout.GitFacts
---@param choice lookout.RepoChoice
---@return lookout.RepoFacts
local function repo_facts(facts, choice)
  return vim.tbl_extend("force", facts, { github = choice, default_branch = default_branch(facts, choice) })
end

---The PRs of `index` whose head is new or moved since `before` (FR-103).
---@param before lookout.PrIndex?
---@param index lookout.PrIndex
---@return { pr: integer, head: lookout.Sha }[]
local function changed_heads(before, index)
  local known = {}
  for _, pr in ipairs(before and before.prs or {}) do
    known[pr.number] = pr.head_oid
  end
  local changed = {}
  for _, pr in ipairs(index.prs) do
    if known[pr.number] ~= pr.head_oid then
      changed[#changed + 1] = { pr = pr.number, head = pr.head_oid }
    end
  end
  return changed
end

-- Shell ---------------------------------------------------------------------------------------------

---@param remotes lookout.GitRemote[]
---@return lookout.GitHubRemote?
local function github_origin(remotes)
  return vim.iter(repo.github_remotes(remotes)):find(function(r)
    return r.name == "origin"
  end)
end

---Inside a flow: the repository the checkout talks to (FR-076). The fork parent is read only when it
---can matter: no override, and a GitHub origin to be the fork of.
---@param ports lookout.LateSessionPorts
---@param facts lookout.GitFacts
---@return lookout.Result<lookout.RepoChoice>
local function choose_repo(ports, facts)
  local override = repo.override_for(ports.config.repos, facts)
  if not override.ok then
    return override
  elseif override.value then
    return repo.choose(facts, nil, override.value)
  end
  local origin = github_origin(facts.remotes)
  if not origin then
    return repo.choose(facts, nil, nil)
  end
  local parent = async.await(ports.gh_for(origin.repo).fork_parent)
  return parent.ok and repo.choose(facts, parent.value, nil) or parent
end

---Runs `fn`; a raise in it surfaces, and what follows still runs.
---@param fn fun()
local function surfacing(fn)
  local good, raised = xpcall(fn, debug.traceback)
  if not good then
    async.surface(tostring(raised))
  end
end

---One refresh in flight: every caller waiting on it, and whether a manual trigger did.
---@class lookout.session.Flight
---@field cbs lookout.Callback<lookout.IndexState>[]
---@field manual boolean

---The repository a Session talks to and the ObjectStore built over it. A refresh replaces the facts (HEAD
---moves); the ObjectStore stays.
---@class lookout.session.Chosen
---@field facts lookout.RepoFacts
---@field objects lookout.ObjectStore

---A flow's failure the ObjectStore already showed; a plain lookout.Err is still to be shown.
---@class lookout.session.ShownErr : lookout.Err
---@field shown true

---What a flow ends with.
---@alias lookout.session.Ended<T> lookout.Result<T> | lookout.session.ShownErr

---@param cwd string
---@param ports lookout.LateSessionPorts
---@param cb lookout.Callback<lookout.Session>
---@return lookout.Session
function M.for_dir(cwd, ports, cb)
  ports.bind_dir(cwd)
  local read_facts = ports.git.facts
  local config = ports.config
  local state = { kind = "empty" } ---@type lookout.IndexState
  local chosen ---@type lookout.session.Chosen?
  local choice_failure ---@type lookout.Error?  why the last choice failed, while none is chosen
  local flight ---@type lookout.session.Flight?
  local listeners = {} ---@type { fn: fun(state: lookout.IndexState) }[]  one entry per subscription
  local session = {} ---@type lookout.Session

  ---Applies an LC-2 event; LC-2 refusing one the Session built is a defect, raised with the step and its
  ---cause (an error outside the closed set), which the flow's handler logs.
  ---@param event lookout.IndexEvent
  local function step(event)
    local t = index_machine.transition(state, event)
    if not t.ok then
      local cause = t.illegal.cause and (": " .. t.illegal.cause) or ""
      error(("session: LC-2 has no %s from %s%s"):format(t.illegal.event, t.illegal.from, cause), 2)
    end
    state = t.state
  end

  ---Shows a failure no one has shown yet (see the header).
  ---@param e lookout.Error
  ---@param manual boolean
  local function show(e, manual)
    if result.split(e).kind == "quiet" then
      return
    end
    surfacing(function()
      if manual then
        ports.notify(result.describe(e), vim.log.levels.ERROR)
      else
        ports.background(e)
      end
    end)
  end

  ---What a flow ends with after a failure: LC-2 driven with it, then its Result.
  ---@param e lookout.Error
  ---@return lookout.Err
  local function failed(e)
    step(index_machine.failure_event(e, ports.now()))
    return result.err(e)
  end

  ---Inside a flow: the git facts, the repository choice and the ObjectStore over it.
  ---@return lookout.Result<nil>
  local function choose()
    local got = async.await(read_facts)
    if not got.ok then
      return got
    end
    local choice = choose_repo(ports, got.value)
    if not choice.ok then
      return choice
    end
    ports.bind_repo(choice.value.repo)
    local facts = repo_facts(got.value, choice.value)
    chosen = {
      facts = facts,
      objects = object_store.new(facts, { git = ports.git, background = ports.background, log = ports.log }),
    }
    choice_failure = nil
    return result.ok(nil)
  end

  ---Inside a flow: the open-PR index; the checkout's facts read again beside it once a repository is
  ---chosen, or the choice made first.
  ---@return lookout.Result<lookout.PrIndex>
  local function read_index()
    local function open_prs(answer)
      ports.gh.open_prs(config.max_prs, answer)
    end
    if not chosen then
      local choice = choose()
      return choice.ok and async.await(open_prs) or choice
    end
    local index, now = unpack(async.all({ open_prs, read_facts }))
    if not index.ok then
      return index
    elseif not now.ok then
      return now
    end
    chosen.facts = repo_facts(now.value, chosen.facts.github)
    return index
  end

  ---Inside a flow: one refresh that goes (LC-2's decide said go).
  ---@param reset boolean
  ---@return lookout.session.Ended<lookout.IndexState>
  local function go(reset)
    if reset then
      step({ kind = "reset" })
    end
    local read = read_index()
    if not read.ok then
      return failed(read.error)
    end
    local index = read.value
    local store = assert(chosen).objects
    local synced = async.await(function(answer)
      store:sync_heads(changed_heads(index_machine.good_index(state), index), answer)
    end)
    if not synced.ok then
      local failure = failed(synced.error)
      if object_store.sync_shown(synced.error) then
        return { ok = false, error = synced.error, shown = true } ---@type lookout.session.ShownErr
      end
      return failure
    end
    step({ kind = "succeed", index = index, at = ports.now() })
    async.await(function(answer)
      store:prune(index, answer) -- a failure is the ObjectStore's to show; the index stands
    end)
    return result.ok(state)
  end

  ---Runs `body` as a flow and hands what it ended with to `done` on the main loop, so a waiter is answered
  ---after its call returned and outside a fast event.
  ---@generic T
  ---@param op string
  ---@param body fun(): lookout.session.Ended<T>
  ---@param done fun(ended: lookout.session.Ended<T>)
  local function run(op, body, done)
    local answer, on_error = async.answering(function(ended)
      vim.schedule(function()
        done(ended)
      end)
    end, op, function(line)
      ports.log(line) -- wrapped: the LogPort is a callable table, and answering takes a function
    end)
    async.effect(function()
      answer(body())
    end, on_error)
  end

  ---Calls every refreshed subscriber with the state, over a copy (one may unsubscribe while called).
  local function refreshed()
    for _, sub in ipairs(vim.list_slice(listeners)) do
      surfacing(function()
        sub.fn(state)
      end)
    end
  end

  ---After a flow that may have chosen: an answer that failed while none is chosen is the choice's.
  ---@param answer lookout.Result
  local function note_choice(answer)
    if not answer.ok and not chosen then
      choice_failure = answer.error
    end
  end

  -- Triggers that arrive while for_dir chooses wait for its answer, then go through refresh as usual.
  local choosing = true
  local deferred = {} ---@type { reason: lookout.RefreshReason, cb: lookout.Callback<lookout.IndexState> }[]

  function session:refresh(reason, cb)
    cb = cb or function() end
    if choosing then
      deferred[#deferred + 1] = { reason = reason, cb = cb }
      return
    elseif flight then
      flight.cbs[#flight.cbs + 1] = cb
      flight.manual = flight.manual or reason == "manual"
      return
    end
    local decision = index_machine.decide(state, reason, ports.now(), config.ttl_s)
    if decision.kind == "go" then
      local f = { cbs = { cb }, manual = reason == "manual" } ---@type lookout.session.Flight
      flight = f
      return run("refresh", function()
        return go(decision.reset)
      end, function(ended)
        flight = nil
        note_choice(ended)
        if not ended.ok and not ended.shown then
          show(ended.error, f.manual)
        end
        local answer = ended.ok and ended or result.err(ended.error) -- waiters get no `shown` mark
        refreshed()
        for _, waiter in ipairs(f.cbs) do
          surfacing(function()
            waiter(answer)
          end)
        end
      end)
    end
    local answer = result.ok(state)
    if decision.kind == "gated" and reason == "manual" then
      answer = result.err({ kind = "rate_limited", reset_at = decision.reset_at })
    end
    vim.schedule(function()
      if not answer.ok then
        show(answer.error, true)
      end
      cb(answer)
    end)
  end

  function session:on_refreshed(fn)
    local sub = { fn = fn }
    listeners[#listeners + 1] = sub
    return function()
      for i, s in ipairs(listeners) do
        if s == sub then
          table.remove(listeners, i)
          return
        end
      end
    end
  end

  function session:index_state()
    return state
  end

  function session:choice()
    if chosen then
      return { kind = "chosen", facts = chosen.facts }
    end
    return choice_failure and { kind = "failed", error = choice_failure } or { kind = "pending" }
  end

  function session:facts()
    return chosen and chosen.facts or error("session: facts() before for_dir chose the repository", 2)
  end

  function session:objects()
    return chosen and chosen.objects or error("session: objects() before for_dir chose the repository", 2)
  end

  run("for_dir", function()
    local choice = choose()
    return choice.ok and result.ok(session) or failed(choice.error)
  end, function(answer)
    choosing = false
    note_choice(answer)
    if not answer.ok then
      show(answer.error, false)
    end
    surfacing(function()
      cb(answer)
    end)
    for _, d in ipairs(deferred) do
      surfacing(function()
        session:refresh(d.reason, d.cb)
      end)
    end
    deferred = {}
  end)
  return session
end

return M
