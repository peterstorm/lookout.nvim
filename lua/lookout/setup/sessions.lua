-- setup/sessions: the Session registry of one setup (ADR-0032; init.lua's own part). One Session per worktree,
-- keyed by its git directory: HEAD, the toplevel and the user's files are the worktree's own. The Sessions of one
-- repository share a lookout.RepoShare, kept per git common directory. Both are found by shell/git_dirs. A directory
-- outside any repository gets a Session of its own, which switches off quietly (not_git_repo). A `.git` pointer or a
-- `commondir` file that cannot be read or names no directory gives the directory a Session that shares nothing, and
-- the registry writes why to that Session's log (:Lookout log). Each Session has its own SessionPorts
-- (ports.session_ports, bound late to its directory and repository).

local async = require("lookout.async")
local git_dirs = require("lookout.shell.git_dirs")
local ports = require("lookout.shell.ports")
local result = require("lookout.core.result")
local Session = require("lookout.orchestrator.session")

local M = {}

---@class lookout.setup.Entry
---@field session lookout.Session
---@field ports lookout.LateSessionPorts
---@field waiting (fun(answer: lookout.Result<lookout.Session>))[]?  what to run once for_dir answers; nil once it did: Session:choice then knows the choice

---The registry: the entry of `dir`'s worktree, made on first use and then handed to `on_made`; nil
---when `dir` is no directory. Its Session runs git in the worktree's top directory, whichever directory asked
---first: that one may be inside `.git`, where git knows no worktree, or be removed later.
---@param cfg lookout.Config
---@param on_made fun(entry: lookout.setup.Entry)
---@return fun(dir: string): lookout.setup.Entry?
function M.new(cfg, on_made)
  local entries = {} ---@type table<string, lookout.setup.Entry>  by git directory
  local shares = {} ---@type table<string, lookout.RepoShare>  by common directory
  return function(dir)
    local real = vim.uv.fs_realpath(dir)
    if not real or vim.fn.isdirectory(real) == 0 then
      return nil
    end
    local found = git_dirs.of(real)
    local key = found.kind ~= "outside" and found.dir or real
    if not entries[key] then
      local share = found.kind == "found" and shares[found.common] or ports.repo_share()
      if found.kind == "found" then
        shares[found.common] = share
      end
      local entry = { ports = ports.session_ports(cfg, share), waiting = {} }
      if found.kind == "fallback" then
        entry.ports.log(
          ("registry: %s, so %s's Session does not know what the repository's other worktrees have open"):format(found.cause, key)
        )
      end
      entry.session = Session.for_dir(found.kind == "outside" and real or found.top, entry.ports, function(answer)
        local waiting = assert(entry.waiting, "lookout: for_dir answered twice")
        entry.waiting = nil
        for _, fn in ipairs(waiting) do
          async.reporting(ports.line_log(entry.ports.log), fn, answer)
        end
      end)
      entries[key] = entry
      on_made(entry)
    end
    return entries[key]
  end
end

---Runs `fn` with `entry`'s repository choice once its Session answered it: now, as the Session has it (a refresh
---may have chosen since a failure), or then.
---@param entry lookout.setup.Entry
---@param fn fun(answer: lookout.Result<lookout.Session>)
function M.when_settled(entry, fn)
  if entry.waiting then
    entry.waiting[#entry.waiting + 1] = fn
    return
  end
  local choice = entry.session:choice()
  assert(choice.kind ~= "pending", "lookout: for_dir answered with its choice pending")
  fn(choice.kind == "failed" and result.err(choice.error) or result.ok(entry.session))
end

return M
