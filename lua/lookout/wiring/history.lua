-- wiring/history: blame to PR, the catch-up since the last look and marking it done (AD-1; FR-060 to
-- FR-062, FR-104). attach(deps) builds one History (orchestrator/history) per Session as wiring/review
-- publishes the Session's review parts (deps.reviews.on_parts), over the parts' Store (the Session's one
-- Store: History reads its commit-prs cache) and the Session's git and gh, and provides each Session's
-- History.catch_up as deps.reviews' catch-up, which the Targets inside the parts forward to. No rule of
-- the history lives here.
--
--   blame_pr (config.keys.blame_pr, <leader>rb)
--                 a global normal-mode map, desc starting "lookout: history "; a key set to false is not
--                 mapped, and another setup unmaps this one's. The buffer and line are taken at the
--                 press; once the current directory's repository is chosen (deps.chosen, which shows a
--                 failed choice), History blames them and the peek float shows the answer (shell/peek
--                 blame: `o` opens the review of the PR or commit). A failure is one line at ERROR, an
--                 object_missing none (the ObjectStore showed it); a buffer shell/buffers cannot
--                 snapshot (wiped or unloaded) is such a failure, naming the buffer.
--                 In vim-fugitive's blame buffers (filetype fugitiveblame) the same key is mapped
--                 buffer-locally by shell/fugitive.attach_blame (desc "lookout: ..."; false maps none,
--                 another setup replaces it): History.blame_commit answers the PR of the commit the
--                 cursor line names, shown the same way (AS-075). A line naming no commit shows the
--                 uncommitted answer; a blame fugitive made in another repository than the current
--                 directory's is refused at ERROR, naming both, and so is one whose repository fugitive
--                 cannot name (the abbreviated commit is never resolved in a guessed repository). A
--                 blame buffer left before the repository is chosen asks nothing.
--   BufLeave      every History drops the buffer's running blame (NFR-006): it never shows.
--   :Review since [<rev>]   reaches History through Targets (deps.reviews.catch_up); the first catch-up's
--                 start point is chosen in shell/start_picker.
--   :Review done, D (caught_up, in a catch-up's panel)
--                 the current tab's catch-up marked done: History moves refs/lookout/last-look/<branch>
--                 to the head the tab reviewed, and one INFO line names the branch and that head. A tab
--                 holding no catch-up says so at WARN; a point another writer moved meanwhile, at WARN;
--                 a failed move, at ERROR.

local History = require("lookout.orchestrator.history")
local history_core = require("lookout.core.history")
local result = require("lookout.core.result")
local buffers = require("lookout.shell.buffers")
local fugitive = require("lookout.shell.fugitive")
local peek = require("lookout.shell.peek")
local ports_mod = require("lookout.shell.ports")
local start_picker = require("lookout.shell.start_picker")

local M = {}

---Every keymap of this module carries a desc starting with this, so a later attach finds them.
local DESC = "lookout: history "

local SHORT = 7

---Unmaps every global normal-mode key an earlier attach mapped.
local function unmap_earlier()
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    if type(m.desc) == "string" and vim.startswith(m.desc, DESC) then
      vim.keymap.del("n", m.lhs)
    end
  end
end

---Whether fugitive's `git_dir` is a git directory of the repository whose common directory is
---`common_dir` (a real path): that directory itself, or a linked worktree's directory inside it.
---@param git_dir string
---@param common_dir string
---@return boolean
local function of_repository(git_dir, common_dir)
  local real = vim.uv.fs_realpath(git_dir) or git_dir
  return real == common_dir or vim.startswith(real, common_dir .. "/")
end

---Why a commit fugitive's blame names cannot be answered from the repository whose common directory is
---`common_dir`: fugitive cannot name the repository it blamed in, or names another. Nil: it is that one.
---The abbreviated rev means nothing outside the repository fugitive blamed in, so neither is guessed.
---@param git_dir string?
---@param common_dir string
---@return lookout.Error?
local function foreign_blame(git_dir, common_dir)
  local detail
  if not git_dir then
    detail = ("fugitive cannot say which repository this blame is of; it is not answered from the current directory's repository %s"):format(common_dir)
  elseif not of_repository(git_dir, common_dir) then
    detail = ("this blame is of %s, not of the current directory's repository %s"):format(git_dir, common_dir)
  else
    return nil
  end
  return { kind = "local_failed", op = "blame", detail = detail }
end

---A Session whose review parts were built: those parts and the History over them.
---@class lookout.wiring.HistoryOf
---@field parts lookout.ReviewParts
---@field history lookout.HistoryOrchestrator

---@param deps lookout.WiringDeps
function M.attach(deps)
  local cfg = deps.config
  local built = {} ---@type table<lookout.Session, lookout.wiring.HistoryOf>
  local peek_view = peek.new({ config = cfg, open_review = deps.open_review })

  ---@param e lookout.Error
  local function report(e)
    if e.kind ~= "object_missing" then
      deps.notify(result.describe(e), vim.log.levels.ERROR)
    end
  end

  ---The History of the Session whose Review holds tab `tab`, with the tab's handle; nil when none does.
  ---@param tab integer
  ---@return lookout.HistoryOrchestrator?, lookout.ReviewHandle?
  local function holding(tab)
    for _, of in pairs(built) do
      local h = of.parts.review:handle(tab)
      if h then
        return of.history, h
      end
    end
    return nil
  end

  ---Marks the catch-up of review tab `tab` done; says so when the tab holds none.
  ---@param tab integer
  local function done(tab)
    local history, h = holding(tab)
    local target = h and h.target
    if not (history and target and target.kind == "since_last_look") then
      return deps.notify("lookout: :Review done marks a catch-up done, and this tab holds none", vim.log.levels.WARN)
    end
    local branch, to = target.branch, target.to
    history:done({ branch = branch, to = to }, function(r)
      if not r.ok then
        return report(r.error)
      elseif not r.value.moved then
        return deps.notify(
          ("lookout: the last look at %s moved meanwhile (now %s); it stays there"):format(branch, r.value.now and r.value.now:sub(1, SHORT) or "gone"),
          vim.log.levels.WARN
        )
      end
      deps.notify(("lookout: caught up on %s at %s"):format(branch, to:sub(1, SHORT)), vim.log.levels.INFO)
    end)
  end

  deps.reviews.on_parts(function(parts)
    local session, ports = parts.session, parts.ports
    built[session] = {
      parts = parts,
      history = History.new(session:objects(), {
        git = ports_mod.local_git(ports.git),
        gh = { commit_prs = ports.gh.commit_prs },
        store = parts.store,
        start_picker = start_picker.new(deps.notify),
        notify = deps.notify,
        now = deps.now,
        default_branch = function()
          return session:facts().default_branch
        end,
        config = cfg,
      }),
    }
    parts.keys.register("caught_up", function(ctx)
      done(ctx.tab)
    end)
  end)

  deps.reviews.provide_catch_up(function(session)
    return assert(built[session], "wiring/history: a catch-up of a Session whose parts were never built").history.catch_up
  end)

  deps.on_buf("BufLeave", function(bufnr)
    for _, of in pairs(built) do
      of.history:buf_leave(bufnr)
    end
  end)

  deps.review_command("done", function()
    done(vim.api.nvim_get_current_tabpage())
  end)

  ---Once the current directory's repository is chosen, and while `bufnr` is still current, asks that
  ---Session's History with `ask` and shows its answer in the peek float.
  ---@param bufnr integer
  ---@param ask fun(history: lookout.HistoryOrchestrator, facts: lookout.RepoFacts, cb: lookout.Callback<lookout.BlameAnswer>)
  local function show_blame(bufnr, ask)
    deps.chosen(function(session, ports)
      if vim.api.nvim_get_current_buf() ~= bufnr then
        return -- left while the repository was chosen: as a BufLeave drops a running blame
      end
      deps.reviews.parts(session, ports) -- builds the Session's History
      local facts = session:facts()
      ask(built[session].history, facts, function(r)
        if not r.ok then
          return report(r.error)
        end
        peek_view.blame(r.value, facts.github.repo)
      end)
    end)
  end

  unmap_earlier()
  if cfg.keys.blame_pr then
    vim.keymap.set("n", cfg.keys.blame_pr, function()
      local bufnr, line = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
      show_blame(bufnr, function(history, facts, cb)
        local snapshot = buffers.snapshot(facts.toplevel, bufnr)
        if not snapshot then
          return cb(result.err({ kind = "local_failed", op = "blame", detail = ("buffer %d is no longer loaded"):format(bufnr) }))
        end
        history:blame(snapshot, line, cb)
      end)
    end, { desc = DESC .. "which PR changed the line" })
  end

  fugitive.attach_blame({
    lhs = cfg.keys.blame_pr,
    parse = history_core.parse_fugitive_blame_line,
    on_pick = function(pick)
      local bufnr = vim.api.nvim_get_current_buf()
      show_blame(bufnr, function(history, facts, cb)
        if pick.kind == "no_commit" then
          return cb(result.ok({ kind = "uncommitted" }))
        end
        local refused = foreign_blame(pick.git_dir, facts.common_dir)
        if refused then
          return cb(result.err(refused))
        end
        history:blame_commit(bufnr, pick.rev, cb)
      end)
    end,
  })
end

return M
