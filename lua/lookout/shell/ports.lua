-- shell/ports: the real ports `setup` builds (AD-1), and the LocalGitPort every module but the
-- ObjectStore holds (AD-22). Types: lookout.SessionPorts, lookout.SetupPorts, lookout.GitPort,
-- lookout.LocalGitPort, lookout.GhPort (types/overlay.lua, CT-2).
--
-- `repo_share()` makes what the Sessions of one repository's worktrees share (lookout.RepoShare, ADR-0032).
--
-- `session_ports(config, share)` answers the SessionPorts one Session is built over; `share` is its repository's,
-- a fresh one when it is left out (no other Session of the repository):
--   * `notify` is notify.line and `background` is notify.background (the owned notification rules,
--     tests/matrix/notify_text_spec.lua and background_notice_spec.lua); `now` reads os.time at each call;
--   * `git` and `gh` are the real adapters, armed with config.timeouts (NFR-022). session_ports has no
--     directory yet, so both are bound late, each once: `bind_dir(dir)` builds git over `dir`;
--     `gh_for(repo)` builds a GhPort over any repository, run in that directory (Session.for_dir's
--     fork-parent lookup on origin); `bind_repo(repo)` builds gh over the repository the Session chose.
--     Their methods exist from the start and answer through the binding at each call, so a value taken
--     before the binding (local_git(ports.git)) follows it. Binding again with the same value keeps the
--     first; another value, or a call before the binding, is the caller's bug, raised. A directory is the
--     same by its real path (a trailing slash, `..` or a symlink to it), a repository by host/owner/name
--     ignoring case, as GitHub matches them. The late ports carry GIT_METHODS and GH_METHODS, and the
--     adapter a binding builds must carry each of them, raised at the binding otherwise;
--     tests/shell/ports_spec.lua holds those lists equal to the adapters' methods and to the port types
--     declared in types/overlay.lua, so none of the three drifts from the others;
--   * `log` is the LogPort: called with a line, it keeps it as a clean, timed note in a bounded ring of
--     its own (log.CAPACITY), beside the process ring `entries()` reads (AD-12). Every record gh_parse
--     drops, and every `diff --git` section core/hunks drops from git's diff, reaches it as one note
--     naming the op and the record or section, never a body (AD-8), and every defect in a call of git or gh as one
--     with its traceback.

local async = require("lookout.async")
local gh = require("lookout.shell.gh")
local git = require("lookout.shell.git")
local log = require("lookout.core.log")
local notify = require("lookout.shell.notify")
local paths = require("lookout.shell.paths")
local process = require("lookout.shell.process")
local text = require("lookout.core.text")

local M = {}

---GitPort's methods (types/overlay.lua).
local GIT_METHODS = {
  "blame_line", "check_attr", "delete_ref", "diff", "diff_files", "facts", "fetch", "hash_object", "is_ancestor",
  "list_refs", "log", "merge_base", "on_a_ref", "read_ref", "resolve_rev", "rev_list_count", "show", "update_ref",
  "worktree_add", "worktree_list", "worktree_remove", "worktree_state",
}

---GhPort's methods (types/overlay.lua).
local GH_METHODS = {
  "auth_status", "commit_prs", "fork_parent", "my_reviews", "open_prs", "pr", "reply", "set_resolved",
  "submit_review", "threads", "viewer",
}

---LocalGitPort's methods (types/overlay.lua): no object read and no fetch (AD-22).
local LOCAL_METHODS = {
  "delete_ref", "facts", "hash_object", "on_a_ref", "read_ref", "resolve_rev", "update_ref", "worktree_add",
  "worktree_list", "worktree_remove", "worktree_state",
}

---One line the log kept, and when.
---@class lookout.LogNote
---@field at integer   os.time when it was logged
---@field line string  one line, sanitized

---The diagnostics port: call it with a line to keep it as a note. types/overlay.lua names it after
---core/log.lua, which declares only the process ring's entries; it is declared here, where it is built.
---@class lookout.LogPort
---@overload fun(line: string)
---@field entries fun(): lookout.LogEntry[]  the process ring (AD-12), oldest first
---@field notes fun(): lookout.LogNote[]     the lines logged here, oldest first, at most log.CAPACITY

---What session_ports answers: SetupPorts whose git and gh are bound late, each once.
---@class lookout.LateSessionPorts : lookout.SetupPorts
---@field log lookout.LogPort
---@field bind_dir fun(dir: string)                              git runs in `dir`, and so does every gh
---@field gh_for fun(repo: lookout.GitHubRepo): lookout.GhPort   a GhPort over `repo` (bind_dir first)
---@field bind_repo fun(repo: lookout.GitHubRepo)                gh answers for `repo` (bind_dir first)

---What a binding holds: the key its value normalized to, and the port built for it.
---@class lookout.ports.Bound<P>
---@field key string
---@field port P

---A write-once binding of values V to one port P (see `binding`).
---@class lookout.ports.Binding<V, P>
---@field bind fun(value: V, make: fun(key: string): P)
---@field get fun(use: string): lookout.ports.Bound<P>

---A write-once binding named `name`, keyed by `key_of`: `bind(value, make)` keeps `make(key)`'s port under
---`value`'s key; a value with the same key again keeps it, another key raises; `get(use)` answers what is
---bound and raises naming `use` before. Keys are only ever `key_of`'s, so two spellings of one value agree.
---@param name string                 the binding call, for its errors
---@param key_of fun(value: any): string
---@return lookout.ports.Binding<any, any>
local function binding(name, key_of)
  local bound ---@type lookout.ports.Bound<any>?
  local self = {}

  function self.bind(value, make)
    local key = key_of(value)
    if bound == nil then
      bound = { key = key, port = make(key) }
    elseif bound.key ~= key then
      error(("shell/ports: %s already bound to %s, not %s"):format(name, bound.key, key), 3)
    end
  end

  function self.get(use)
    if bound == nil then
      error(("shell/ports: %s before %s"):format(use, name), 3)
    end
    return bound
  end

  return self
end

---A directory's key: its real path, or its absolute normalized path when it does not resolve.
---@param dir string
---@return string
local function dir_key(dir)
  local abs = paths.absolute(dir)
  return vim.uv.fs_realpath(abs) or abs
end

---A repository's key: host/owner/name, lowercased, as GitHub matches them.
---@param repo lookout.GitHubRepo
---@return string
local function repo_key(repo)
  return ("%s/%s/%s"):format(tostring(repo.host), tostring(repo.owner), tostring(repo.name)):lower()
end

---`port` itself, once it is shown to carry every one of `methods`; a port lacking one is the caller's bug,
---raised naming it (`what`), so a method missing from an adapter fails where the port is built, not at
---some later call.
---@generic P
---@param methods string[]
---@param port P
---@param what string
---@return P
local function conforming(methods, port, what)
  for _, m in ipairs(methods) do
    assert(vim.is_callable(port[m]), ("%s has no method %s"):format(what, m))
  end
  return port
end

---A port carrying every one of `methods`, each answering through the port `b` holds at the call.
---@param methods string[]
---@param b lookout.ports.Binding<any, table>
---@param use string
---@return table
local function late(methods, b, use)
  local port = {}
  for _, m in ipairs(methods) do
    port[m] = function(...)
      return b.get(use).port[m](...)
    end
  end
  return port
end

---A LogPort keeping its own notes, the newest log.CAPACITY.
---@return lookout.LogPort
local function log_port()
  local notes = {} ---@type lookout.LogNote[]
  return setmetatable({
    entries = process.entries,
    notes = function()
      return vim.deepcopy(notes)
    end,
  }, {
    __call = function(_, line)
      notes[#notes + 1] = { at = os.time(), line = text.single_line(text.sanitize(line)) }
      if #notes > log.CAPACITY then
        table.remove(notes, 1)
      end
    end,
  })
end

---A LogPort as the plain function every module but the log view takes: the LogPort is a callable table.
---@param log lookout.LogPort
---@return fun(line: string)
function M.line_log(log)
  return function(line)
    log(line)
  end
end

---@return lookout.RepoShare
function M.repo_share()
  return { retained = { prs = {}, oids = {} }, fetches = async.lane(), checkouts = async.lane() }
end

---The SessionPorts one Session is built over, its adapters armed with config.timeouts.
---@param config lookout.Config
---@param share lookout.RepoShare?
---@return lookout.LateSessionPorts
function M.session_ports(config, share)
  local dir = binding("bind_dir", dir_key) --[[@as lookout.ports.Binding<string, lookout.GitPort>]]
  local repo = binding("bind_repo", repo_key) --[[@as lookout.ports.Binding<lookout.GitHubRepo, lookout.GhPort>]]
  local logged = log_port()
  local log_line = M.line_log(logged)

  ---@param op string
  ---@param dropped lookout.GhDropped[]
  local function on_dropped(op, dropped)
    for _, d in ipairs(dropped) do
      logged(("gh %s dropped %s %s: %s"):format(op, d.record, d.id or "(no id)", d.reason))
    end
  end

  ---@param op string
  ---@param dropped lookout.hunks.Dropped[]
  local function on_git_dropped(op, dropped)
    for _, d in ipairs(dropped) do
      if d.reason == "names no path" then
        logged(("git %s dropped section %d (%s): %s"):format(op, d.section, d.header, d.reason))
      else
        ---@cast d lookout.hunks.DroppedLine
        logged(("git %s section %d (%s) line %d: %s"):format(op, d.section, d.header, d.line, d.reason))
      end
    end
  end

  ---@param cwd string
  ---@param r lookout.GitHubRepo
  ---@return lookout.GhPort
  local function gh_over(cwd, r)
    return conforming(GH_METHODS, gh.new({ cwd = cwd, repo = r, on_dropped = on_dropped, log = log_line }, config.timeouts), "shell/ports: gh")
  end

  return {
    git = late(GIT_METHODS, dir, "git used"),
    gh = late(GH_METHODS, repo, "gh used"),
    shared = share or M.repo_share(),
    now = function()
      return os.time()
    end,
    notify = notify.line,
    background = notify.background,
    log = logged,
    config = config,
    bind_dir = function(d)
      dir.bind(d, function(key)
        return conforming(GIT_METHODS, git.new(key, config.timeouts, on_git_dropped, log_line), "shell/ports: git")
      end)
    end,
    gh_for = function(r)
      return gh_over(dir.get("gh_for").key, r)
    end,
    bind_repo = function(r)
      local cwd = dir.get("bind_repo").key
      repo.bind(r, function()
        return gh_over(cwd, r)
      end)
    end,
  }
end

---The LocalGitPort over `port`: exactly LocalGitPort's methods, each `port`'s own (AD-22). A port
---lacking one is the caller's bug, raised.
---@param port lookout.GitPort
---@return lookout.LocalGitPort
function M.local_git(port)
  conforming(LOCAL_METHODS, port, "ports.local_git: git")
  local out = {}
  for _, m in ipairs(LOCAL_METHODS) do
    out[m] = port[m]
  end
  return out
end

return M
