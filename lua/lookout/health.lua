-- health: `:checkhealth lookout` (FR-155; FR-076, FR-010, FR-106, AD-12). Names each problem and how to
-- fix it: setup, the GitHub CLI and its account, the GitHub repository in use, its open-PR index (the PRs
-- max_prs hides, through core/target's sentence) and the private checkouts lookout keeps because
-- removing them would lose work, Neovim, git and LuaJIT ffi, the optional integrations (relay.nvim with the
-- relay keys that send review context, vim-fugitive, telescope.nvim), and the last failed run of each
-- kind in the ring log, a non-zero exit under its operation, so that one's never hides another's.
--
--   report(facts) -> Section[]   pure: the whole report as data, from what the shell gathered
--   check()                      the shell: gathers the facts, then renders the report through vim.health
--
-- check() asks `require("lookout").health_deps()` for the configuration, the Session of the current
-- directory and the private checkouts that Session keeps (init.lua provides them once setup ran; nil
-- before). It waits, on the event loop, for that Session's repository choice and for its own reads
-- (`gh --version`, `gh auth status` for the chosen repository's host, `git --version`), each bounded by
-- the configured timeouts, since vim.health reads a check synchronously; one broken off with Ctrl-C is told
-- as interrupted. It notifies nothing and changes nothing.

local result = require("lookout.core.result")
local target = require("lookout.core.target")
local text = require("lookout.core.text")
local wait = require("lookout.shell.wait")

local M = {}

---One vim.health entry, one line of text. Its level names the vim.health reporter: an OK or an info line
---says how things are and carries no advice; a warning or an error is a problem and always says how to
---fix it. Built only by ok/info/warn/fail below.
---@alias lookout.health.Entry
---| { level: "ok" | "info", text: string }
---| { level: "warn" | "error", text: string, advice: string[] }   advice never empty

---@class lookout.health.Section
---@field title string
---@field entries lookout.health.Entry[]  never empty

---The GitHub repository of the current directory's Session (FR-076).
---@alias lookout.health.Repository
---| { kind: "chosen", choice: lookout.RepoChoice, state: lookout.IndexState, kept: lookout.KeptCheckout[] }   -- kept: the closed PRs' private checkouts not removed (FR-106)
---| { kind: "unchosen", error: lookout.Error }      -- the Session's choice() failed
---| { kind: "pending", waited_ms: integer }         -- the choice had not finished when the check gave up
---| { kind: "interrupted" }                         -- the user broke off the wait for the choice
---| { kind: "no_session", dir: string }             -- health_deps' session_for answered none for dir
---| { kind: "unreadable", detail: string }          -- the Session's choice() raised, which only a defect does

---Whether setup ran; only then is there a Session to ask about the repository.
---@alias lookout.health.Setup
---| { kind: "ready", repository: lookout.health.Repository }
---| { kind: "not_run" }
---| { kind: "load_failed", detail: string }        -- require("lookout") raised

---One of relay's selection keys, which lookout shadows in review files and thread floats (FR-151): its
---lhs as keytrans shows it and the action shell/relay gives it.
---@class lookout.health.RelayKey
---@field lhs string
---@field action lookout.RelayAction

---@alias lookout.health.Relay
---| { kind: "active", keys: lookout.health.RelayKey[] }   -- keys: relay's global maps, Normal then Visual mode
---| { kind: "absent" }                             -- not installed
---| { kind: "broken", detail: string }             -- installed, but require("relay") raised

---An optional plugin lookout uses when it loads (telescope.nvim for the pickers).
---@alias lookout.health.Plugin
---| { kind: "active" }
---| { kind: "absent" }                             -- not installed
---| { kind: "broken", detail: string }             -- installed, but requiring it raised

---Everything the report is built from.
---@class lookout.HealthFacts
---@field setup lookout.health.Setup
---@field neovim vim.Version                   the running Neovim, as vim.version() answers it
---@field ffi boolean                          require("ffi") loads (the state file's lock needs it)
---@field gh lookout.Result                    Result<vim.Version>: `gh --version`'s X.Y.Z (shell/gh)
---@field auth lookout.Result                  Result<lookout.GhAuth>
---@field git lookout.Result                   Result<vim.Version>: `git --version`'s X.Y.Z (shell/git)
---@field relay lookout.health.Relay
---@field fugitive boolean
---@field telescope lookout.health.Plugin
---@field log lookout.LogEntry[]               the ring log, oldest first
---@field now integer                          epoch seconds, on the clock the log's `at` is on

---What `require("lookout").health_deps()` answers once setup ran.
---@class lookout.HealthDeps
---@field config lookout.Config
---@field session_for fun(dir: string): lookout.Session?
---@field kept_checkouts fun(session: lookout.Session): lookout.KeptCheckout[]   the Session's private checkouts of closed PRs kept because removing them would lose work (Checkouts:kept)

-- Pure ------------------------------------------------------------------------------------------------

local MIN_NEOVIM = vim.version.parse("0.10.0")
local MIN_GIT = vim.version.parse("2.40.0") -- `git check-attr --source` (generated-file detection)
local INSTALL_GH = "install the GitHub CLI from https://cli.github.com and put gh on PATH"
local SEE_LOG = "see :Lookout log for the run that failed"

---@param s string
---@return string
local function clean(s)
  return text.single_line(text.sanitize(s))
end

---The error's line in the closed set, without the `lookout: ` prefix a notification carries.
---@param e lookout.Error
---@return string
local function line(e)
  return (result.describe(e):gsub("^lookout: ", "", 1))
end

---@param t string
---@return lookout.health.Entry
local function ok(t)
  return { level = "ok", text = t }
end

---@param t string
---@return lookout.health.Entry
local function info(t)
  return { level = "info", text = t }
end

---@param level "warn" | "error"
---@param t string
---@param advice string[]  never empty: a problem always says how to fix it
---@return lookout.health.Entry
local function problem(level, t, advice)
  assert(#advice > 0, "health: a warning or an error without advice")
  return { level = level, text = t, advice = advice }
end

---@param t string
---@param advice string[]
---@return lookout.health.Entry
local function warn(t, advice)
  return problem("warn", t, advice)
end

---@param t string
---@param advice string[]
---@return lookout.health.Entry
local function fail(t, advice)
  return problem("error", t, advice)
end

---@param v vim.Version
---@return string
local function version_text(v)
  return clean(tostring(v))
end

---A threshold as a sentence names it: "0.10".
---@param v vim.Version
---@return string
local function release(v)
  return ("%d.%d"):format(v.major, v.minor)
end

---@param v vim.Version
---@param min vim.Version
---@return boolean
local function at_least(v, min)
  return vim.version.cmp(v, min) >= 0
end

---How to log in to `host` (already cleaned).
---@param host string
---@return string
local function login_advice(host)
  return ("run `gh auth login --hostname %s`"):format(host)
end

---How to fix each error kind the repository choice or the index can end with.
---@type table<string, fun(e: lookout.Error): string[]>
local ADVICE = {
  gh_missing = function()
    return { INSTALL_GH }
  end,
  gh_unauthenticated = function(e)
    return { login_advice(clean(e.host)) }
  end,
  no_github_remote = function()
    return {
      "add a GitHub remote: `git remote add origin git@github.com:<owner>/<name>.git`",
      'or name the repository for this checkout in setup\'s `repos` setting: { ["<checkout>"] = "<owner>/<name>" }',
    }
  end,
  not_git_repo = function()
    return { "run :checkhealth lookout from inside a git checkout" }
  end,
  rate_limited = function()
    return { "wait for the reset: lookout reads the index again on its own" }
  end,
  fetch_failed = function(e)
    if not e.git_login then
      return { SEE_LOG }
    end
    return { ("run `%s`: git then uses gh's login"):format(result.git_login_command(e.git_login.host)), "then run `:Review refresh`" }
  end,
}

---@param e lookout.Error
---@return string[]
local function advice_for(e)
  local advise = ADVICE[e.kind]
  return advise and advise(e) or { SEE_LOG }
end

---@param gh lookout.Result
---@param auth lookout.Result
---@return lookout.health.Entry[]
local function github_entries(gh, auth)
  local out = {}
  if gh.ok then
    out[1] = ok("GitHub CLI: gh " .. version_text(gh.value))
  elseif gh.error.kind == "gh_missing" then
    out[1] = fail(line(gh.error), { INSTALL_GH })
  else
    out[1] = fail("gh --version failed: " .. line(gh.error), { "check that `gh --version` runs in a terminal" })
  end
  if auth.ok then
    local host = clean(auth.value.host)
    if auth.value.login then
      out[#out + 1] = ok(("logged in to %s as %s"):format(host, clean(auth.value.login)))
    else
      out[#out + 1] = warn(("gh knows %s but names no account logged in to it"):format(host), { login_advice(host) })
    end
  elseif auth.error.kind == "gh_unauthenticated" then
    out[#out + 1] = fail(line(auth.error), advice_for(auth.error))
  elseif auth.error.kind ~= "gh_missing" then -- a missing gh is the entry above
    out[#out + 1] = fail("gh auth status failed: " .. line(auth.error), {
      "run `gh auth status` in a terminal",
      "if it is not logged in, run `gh auth login`",
    })
  end
  return out
end

---How the repository in use was chosen (FR-076).
---@type table<string, fun(choice: lookout.RepoChoice): string>
local CHOSEN_BY = {
  origin = function()
    return "origin's repository"
  end,
  fork_parent = function(choice)
    local via = choice.fetch.kind == "remote" and (", through remote " .. clean(choice.fetch.remote)) or ""
    return "the repository origin was forked from" .. via
  end,
  override = function()
    return "chosen by the `repos` setting"
  end,
}

---The PRs max_prs hides, if any (FR-010): never a problem.
---@param index lookout.PrIndex
---@return lookout.health.Entry[]
local function hidden_entries(index)
  local hidden = target.hidden_line(index)
  return hidden and { info(hidden .. ": raise max_prs in setup() to index more") } or {}
end

---@param state lookout.IndexState
---@return lookout.health.Entry[]
local function index_entries(state)
  if state.kind == "empty" then
    return { info("the open-PR index is not read yet: lookout reads it when a file of this repository is opened") }
  elseif state.kind == "fresh" then
    return hidden_entries(state.index)
  elseif state.kind == "stale" then
    local out = hidden_entries(state.index)
    out[#out + 1] = warn("the open-PR index is stale: " .. line(state.error), advice_for(state.error))
    return out
  elseif state.kind == "failing" then
    return { warn("the open-PR index failed: " .. line(state.error), advice_for(state.error)) }
  end
  return { fail("the overlay is off for this repository: " .. line(state.reason), advice_for(state.reason)) }
end

---`s` as one word of a POSIX shell's command line: as it is when no character in it means anything there, else
---single-quoted.
---@param s string
---@return string
local function shell_word(s)
  if s:find("^[%w/._@%%+=:,-]+$") then
    return s
  end
  return "'" .. s:gsub("'", [['\'']]) .. "'"
end

---Why a closed PR's private checkout is kept, and how to let it go: lookout removes it on a refresh once
---nothing would be lost.
---@type table<string, fun(k: lookout.KeptCheckout): string, string>
local KEPT_FOR = {
  uncommitted = function()
    return "it has uncommitted changes", "commit them on a branch or discard them there"
  end,
  ignored = function()
    return "it holds files git ignores (such as a `.env`, or installed packages)", "move what you want to keep and delete the rest"
  end,
  unsaved = function()
    return "a file in it has unsaved edits in this or another Neovim, or in the swap file of one that died",
      "write them (`:wall`) or recover them (`:recover`) and commit them on a branch, or discard them"
  end,
  commits = function(k)
    return ("its commits up to %s are on no branch"):format(k.head:sub(1, 7)),
      ("keep them: `git branch <name> %s`, in the repository"):format(k.head)
  end,
}

---One warning per private checkout kept because removing it would lose work (FR-106).
---@param kept lookout.KeptCheckout[]
---@return lookout.health.Entry[]
local function kept_entries(kept)
  return vim.tbl_map(function(k)
    local d = clean(k.dir)
    local arg = shell_word(text.sanitize(k.dir)) -- its runs of spaces stay: the command must name the directory
    local why, cure = KEPT_FOR[k.kind](k)
    return warn(("private checkout %s is kept: its PR is closed and %s"):format(d, why), {
      cure .. "; lookout removes the checkout on the next refresh",
      ("or remove it yourself, with what it holds: `git worktree remove --force %s`"):format(arg),
    })
  end, kept)
end

---@param repository lookout.health.Repository
---@return lookout.health.Entry[]
local function repository_entries(repository)
  if repository.kind == "chosen" then
    local choice = repository.choice
    local repo = choice.repo
    local head = ok(("GitHub repository in use: %s/%s on %s (%s)"):format(
      clean(repo.owner),
      clean(repo.name),
      clean(repo.host),
      CHOSEN_BY[choice.reason](choice)
    ))
    return vim.list_extend({ head, unpack(index_entries(repository.state)) }, kept_entries(repository.kept))
  elseif repository.kind == "unchosen" then
    local e = repository.error
    local headline = e.kind == "no_github_remote" and "no GitHub remote" or "no GitHub repository is in use"
    return { fail(headline .. ": " .. line(e), advice_for(e)) }
  elseif repository.kind == "pending" then
    return {
      warn(("the repository choice did not finish within %d ms"):format(repository.waited_ms), {
        "run :checkhealth lookout again",
        SEE_LOG,
      }),
    }
  elseif repository.kind == "interrupted" then
    return { warn("the wait for the repository choice was interrupted", { "run :checkhealth lookout again" }) }
  elseif repository.kind == "unreadable" then
    return {
      fail("lookout cannot read the repository this directory's session chose: " .. clean(repository.detail), {
        "this is a lookout bug: report it with the line above",
        SEE_LOG,
      }),
    }
  end
  return {
    warn(("lookout has no session for %s, so no repository is in use"):format(clean(repository.dir)), {
      "run :checkhealth lookout from a directory of a git checkout",
    }),
  }
end

---The setup line and, once setup ran, the repository section: the one match over the Setup.
---@param setup lookout.health.Setup
---@return lookout.health.Section setup
---@return lookout.health.Section? repository
local function setup_sections(setup)
  local function titled(entry)
    return { title = "lookout: setup", entries = { entry } }
  end
  if setup.kind == "ready" then
    return titled(ok("setup() has run")), { title = "lookout: repository", entries = repository_entries(setup.repository) }
  elseif setup.kind == "not_run" then
    return titled(fail("setup() has not run, so lookout is not started", { 'call require("lookout").setup() in your config' }))
  end
  return titled(fail("lookout failed to load: " .. clean(setup.detail), { "reinstall lookout.nvim; :messages may say more" }))
end

---@param neovim vim.Version
---@return lookout.health.Entry
local function neovim_entry(neovim)
  local v = version_text(neovim)
  if at_least(neovim, MIN_NEOVIM) then
    return ok("Neovim " .. v)
  end
  local min = release(MIN_NEOVIM)
  return fail(("Neovim %s is older than %s, which lookout needs"):format(v, min), { ("upgrade Neovim to %s or later"):format(min) })
end

---@param git lookout.Result
---@return lookout.health.Entry
local function git_entry(git)
  if not git.ok then
    return fail("git cannot run: " .. line(git.error), { "install git and put it on PATH" })
  end
  local v = version_text(git.value)
  if at_least(git.value, MIN_GIT) then
    return ok("git " .. v)
  end
  local min = release(MIN_GIT)
  return warn(("git %s is older than %s: generated files are recognized by lockfile name only"):format(v, min), {
    ("upgrade git to %s or later: `git check-attr --source` needs it"):format(min),
  })
end

---@param available boolean
---@return lookout.health.Entry
local function ffi_entry(available)
  if available then
    return ok("LuaJIT ffi is available: the review state file is locked while it is written")
  end
  return fail("LuaJIT ffi is not available: lookout cannot lock its state file, so drafts and review state are never saved", {
    "use a Neovim built with LuaJIT (every official Linux and macOS build is)",
  })
end

---relay's selection keys as the detail line names them, each lhs once: "\as draft, \aa ask".
---@param keys lookout.health.RelayKey[]
---@return string
local function key_list(keys)
  local named, seen = {}, {}
  for _, k in ipairs(keys) do
    if not seen[k.lhs] then
      seen[k.lhs] = true
      named[#named + 1] = ("%s %s"):format(clean(k.lhs), clean(k.action))
    end
  end
  return table.concat(named, ", ")
end

---relay's state, then (when active) which of its keys send review context (FR-151, FR-153).
---@param relay lookout.health.Relay
---@return lookout.health.Entry[]
local function relay_entries(relay)
  if relay.kind == "active" then
    local keys = #relay.keys > 0
        and info(("relay.nvim: in review files and thread floats its keys send review context: %s; lookout never posts or drafts what an agent writes"):format(key_list(relay.keys)))
      or info("relay.nvim: none of relay's selection keys is mapped (its setup's keymaps are off), so review selections reach it only through relay's own commands")
    return { ok("relay.nvim: active, review selections can be sent to relay"), keys }
  elseif relay.kind == "absent" then
    return { info("relay.nvim: not active (optional: install relay.nvim to send review selections to it)") }
  end
  return {
    warn('relay.nvim: not active, require("relay") failed: ' .. clean(relay.detail), {
      "fix relay.nvim's installation; lookout works without it",
    }),
  }
end

---@param active boolean
---@return lookout.health.Entry
local function fugitive_entry(active)
  if active then
    return ok("vim-fugitive: active, read-only review files are its object buffers: :Gdiffsplit and :GBrowse work in them; in its blame buffers lookout's blame key (keys.blame_pr) shows the line's pull request")
  end
  return info("vim-fugitive: not active (optional: install vim-fugitive for :Gdiffsplit and :GBrowse in read-only review files, and the pull request of a line in its blame buffers)")
end

---@param telescope lookout.health.Plugin
---@return lookout.health.Entry
local function telescope_entry(telescope)
  if telescope.kind == "active" then
    return ok("telescope.nvim: active, lookout's pickers use it")
  elseif telescope.kind == "absent" then
    return info("telescope.nvim: not active (optional: lookout's pickers use vim.ui.select without it)")
  end
  return warn('telescope.nvim: not active, require("telescope") failed: ' .. clean(telescope.detail), {
    "fix telescope.nvim's installation; lookout's pickers use vim.ui.select meanwhile",
  })
end

---@param seconds integer
---@return string
local function ago(seconds)
  local s = math.max(0, seconds)
  if s < 120 then
    return ("%d s ago"):format(s)
  elseif s < 7200 then
    return ("%d min ago"):format(math.floor(s / 60))
  end
  return ("%d h ago"):format(math.floor(s / 3600))
end

---What a failed run is filed under: its error kind, that it was stopped at its timeout, or the operation whose
---command exited non-zero.
---@param e lookout.LogEntry
---@return string
local function failure_kind(e)
  if e.error_kind then
    return "error " .. e.error_kind
  end
  return e.outcome == "timed_out" and "timed out" or "exit of " .. e.op
end

---@param e lookout.LogEntry
---@param now integer
---@return string
local function failure_line(e, now)
  local run = ("%s (%s), %s"):format(clean(e.argv_summary), clean(e.op), ago(now - e.at))
  if e.error_kind then
    return ("last %s: %s"):format(clean(e.error_kind), run)
  elseif e.outcome == "timed_out" then
    return ("last timed out run: %s, stopped at %d ms"):format(run, e.timeout_ms)
  end
  return ("last non-zero exit: %s, after %d ms"):format(run, e.ms)
end

---The newest failed run of each kind, newest first (AD-12): history, never a problem of its own.
---@param log lookout.LogEntry[]
---@param now integer
---@return lookout.health.Entry[]
local function failure_entries(log, now)
  local seen, out = {}, {}
  for i = #log, 1, -1 do
    local e = log[i]
    local kind = failure_kind(e)
    if e.outcome ~= "ok" and not seen[kind] then
      seen[kind] = true
      out[#out + 1] = info(failure_line(e, now))
    end
  end
  if #out == 0 then
    return { info(("no failed run in the log of the last %d runs"):format(#log)) }
  end
  return out
end

---The whole report, section by section. Pure: `facts` is not changed.
---@param facts lookout.HealthFacts
---@return lookout.health.Section[]
function M.report(facts)
  local setup, repository = setup_sections(facts.setup)
  local sections = { setup, { title = "lookout: GitHub CLI", entries = github_entries(facts.gh, facts.auth) } }
  sections[#sections + 1] = repository -- none before setup ran
  vim.list_extend(sections, {
    { title = "lookout: Neovim, git and LuaJIT", entries = { neovim_entry(facts.neovim), git_entry(facts.git), ffi_entry(facts.ffi) } },
    {
      title = "lookout: integrations",
      entries = vim.list_extend(relay_entries(facts.relay), { fugitive_entry(facts.fugitive), telescope_entry(facts.telescope) }),
    },
    { title = "lookout: recent failures", entries = failure_entries(facts.log, facts.now) },
  })
  return sections
end

-- Shell -----------------------------------------------------------------------------------------------

local SLACK_MS = 1000 -- past the adapters' own timeouts: their answer is resumed through vim.schedule
local DEFAULT_HOST = "github.com"

---Whether setup ran, and its dependencies when it did.
---@return { kind: "ready", deps: lookout.HealthDeps } | { kind: "not_run" } | { kind: "load_failed", detail: string }
local function load_setup()
  local loaded, lookout = pcall(require, "lookout")
  if not loaded then
    return { kind = "load_failed", detail = tostring(lookout) }
  end
  local deps = type(lookout) == "table" and vim.is_callable(lookout.health_deps) and lookout.health_deps() or nil
  return deps and { kind = "ready", deps = deps } or { kind = "not_run" }
end

---The Session's repository once its choice settled, else nil while it is pending. choice() is total, so
---a raise from it is a defect, answered at once as unreadable.
---@param deps lookout.HealthDeps
---@param session lookout.Session
---@return lookout.health.Repository?
local function settled(deps, session)
  local read, choice = pcall(session.choice, session)
  if not read then
    return { kind = "unreadable", detail = tostring(choice) }
  end
  ---@cast choice lookout.SessionChoice
  if choice.kind == "chosen" then
    return { kind = "chosen", choice = choice.facts.github, state = session:index_state(), kept = deps.kept_checkouts(session) }
  elseif choice.kind == "failed" then
    return { kind = "unchosen", error = choice.error }
  elseif choice.kind == "pending" then
    return nil
  end
  error(("health: a Session choice outside pending, chosen and failed: %s"):format(vim.inspect(choice)))
end

---The repository of `dir`'s Session, waiting up to `ms` for its choice.
---@param deps lookout.HealthDeps
---@param dir string
---@param ms integer
---@return lookout.health.Repository
local function repository_of(deps, dir, ms)
  local session = deps.session_for(dir)
  if not session then
    return { kind = "no_session", dir = dir }
  end
  local repository
  local ended = wait(ms, function()
    repository = settled(deps, session)
    return repository ~= nil
  end)
  return repository or (ended == "interrupted" and { kind = "interrupted" } or { kind = "pending", waited_ms = ms })
end

---Starts every read in `reads` and waits up to `ms` for all their answers; one that has not answered
---by then, or when the user broke off the wait, answers local_failed{op = "health"}.
---@param reads table<string, fun(cb: lookout.Callback<any>)>
---@param ms integer
---@return table<string, lookout.Result>
local function answers(reads, ms)
  local got = {}
  for name, start in pairs(reads) do
    start(function(r)
      got[name] = r
    end)
  end
  local ended = wait(ms, function()
    for name in pairs(reads) do
      if got[name] == nil then
        return false
      end
    end
    return true
  end)
  local why = ended == "interrupted" and "had not answered when the wait was interrupted" or ("gave no answer within %d ms"):format(ms)
  for name in pairs(reads) do
    got[name] = got[name] or result.err({ kind = "local_failed", op = "health", detail = ("%s %s"):format(name, why) })
  end
  return got
end

---An optional plugin's state, detected by shell/optional_plugin exactly as shell/relay and shell/picker
---detect it: loaded is active, absent is absent, broken carries its load error.
---@param module string
---@return lookout.health.Plugin
local function plugin_state(module)
  local loaded = require("lookout.shell.optional_plugin").load(module)
  if loaded.kind == "loaded" then
    return { kind = "active" }
  elseif loaded.kind == "absent" then
    return { kind = "absent" }
  end
  return { kind = "broken", detail = loaded.error }
end

---relay.nvim's state and, when active, its selection keys as shell/relay finds them in the global maps.
---@return lookout.health.Relay
local function relay_state()
  local state = plugin_state("relay")
  if state.kind ~= "active" then
    return state
  end
  local relay = require("lookout.shell.relay")
  local keys = {}
  for _, mode in ipairs({ "n", "x" }) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      local action = relay.action_of(m.desc)
      if action then
        keys[#keys + 1] = { lhs = vim.fn.keytrans(m.lhsraw), action = action }
      end
    end
  end
  return { kind = "active", keys = keys }
end

---Everything the report needs, read from the running editor for the current directory.
---@return lookout.HealthFacts
local function gather()
  local dir = vim.fn.getcwd()
  local loaded = load_setup()
  local config = loaded.kind == "ready" and loaded.deps.config or assert(require("lookout.core.config").parse({}).value)
  local timeouts = config.timeouts

  -- the choice reads git facts, then maybe origin's fork parent from GitHub
  local repository = loaded.kind == "ready" and repository_of(loaded.deps, dir, timeouts.git_ms + timeouts.gh_ms + SLACK_MS) or nil
  local setup = repository and { kind = "ready", repository = repository } or loaded ---@type lookout.health.Setup
  local host = repository and repository.kind == "chosen" and repository.choice.repo.host or DEFAULT_HOST

  local gh, git = require("lookout.shell.gh"), require("lookout.shell.git")
  local read = answers({
    gh = function(cb)
      gh.version(dir, timeouts, cb)
    end,
    auth = function(cb)
      gh.auth_status_for(host, dir, timeouts, cb)
    end,
    git = function(cb)
      git.version(dir, timeouts, cb)
    end,
  }, math.max(2 * timeouts.gh_ms, timeouts.git_ms) + SLACK_MS) -- a failed auth read also reads the rate limit

  return {
    setup = setup,
    neovim = vim.version(),
    ffi = (pcall(require, "ffi")),
    gh = read.gh,
    auth = read.auth,
    git = read.git,
    relay = relay_state(),
    fugitive = require("lookout.shell.fugitive").active(),
    telescope = plugin_state("telescope"),
    log = require("lookout.shell.process").entries(), -- after the reads: they are in it
    now = os.time(),
  }
end

---`:checkhealth lookout`. Each level names its vim.health reporter; only warn and error carry advice.
function M.check()
  for _, section in ipairs(M.report(gather())) do
    vim.health.start(section.title)
    for _, e in ipairs(section.entries) do
      vim.health[e.level](e.text, e.advice)
    end
  end
end

return M
