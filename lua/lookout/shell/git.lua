-- shell/git: the GitPort adapter (AD-8, AD-22, NFR-022), the anti-corruption layer between git and
-- lookout. The only file that passes exe = "git" to shell/process.lua, and it runs only argv that
-- core/gitcmd builds. `new(cwd, timeouts, on_dropped, log)` binds a port to one directory; every method
-- answers its callback exactly once with a lookout.Result, and raises only when that callback is not a
-- function. A `diff --git` section core/hunks cannot read (one naming no path) is left out of diff's
-- answer and reported to on_dropped with the op that read it: its section number, header line and reason,
-- never its body.
--
-- What a call answers:
--   * gitcmd refuses an argument → gitcmd's local_failed{op = "gitcmd.<op>"}, before any process runs;
--   * the process could not run → process's error, as it answered it;
--   * git finds no work tree holding cwd → not_git_repo from facts, local_failed{op} from the methods
--     that need the common directory (worktree_add, worktree_remove, worktree_state). Whether it found one is
--     read from the file system (no `.git` in cwd or above it, or cwd inside the `.git` git found), not
--     from git's message, which is localized. Any other refusal of the repository (safe.directory, a
--     repository git cannot read) → local_failed{op} carrying git's exit;
--   * a `git fetch` past timeouts.fetch_ms → fetch_failed{from = "remote", op = "fetch"}, any other
--     command past timeouts.git_ms → local_failed{op}; either detail names the timeout. A timeout is
--     never a missing object (FR-074);
--   * a `git fetch` that fails → fetch_failed{from = "remote", op = "fetch"}, with git_login when git had
--     no login for the remote's host or was refused with it (git_parse.git_login);
--   * an object read (merge_base, diff, diff_files, show, rev_list_count, is_ancestor, log, blame_line,
--     check_attr, worktree_add) git refuses → object_missing{sha} when the repository lacks a commit
--     the call named, decided by asking git for each one (`rev-parse --verify`: its messages are
--     localized and `show` says the same for a missing commit as for a missing path), else
--     local_failed{op} (worktree_failed for worktree_add), also when a probe itself fails. check_attr
--     probes before it reads, and answers a probe that fails as that failure. The refetch is the
--     ObjectStore's (AD-22);
--   * any other exit git reports as a failure → local_failed{op} (worktree_failed for the private
--     checkouts), the detail carrying the exit status and a cleaned excerpt of git's stderr;
--   * output that does not parse into the method's typed answer → local_failed{op};
--   * a defect in the method itself → local_failed{op}, then surfaced on the next tick (FR-032).
--
-- Git's output is read by core/git_parse (AD-2) and, for a diff, core/hunks: pure, and tested from plain
-- strings. core/git_parse also reads the exits that are an answer (ancestry, resolve_rev, facts, version, a
-- commit probe) and words every failing one. This file runs the argv, reads the file system and probes for
-- missing commits, and it judges the exits that decide what it does next or carry no output to read: those
-- of fetch and worktree_remove (`effect`), of `locate` and worktree_add, and of delete_ref and update_ref,
-- which on a failing exit read where the ref is now to tell a ref already gone, or a compare-and-swap that
-- missed, from a refusal.
--
-- facts answers lookout.GitFacts, the part git alone can report, as types/overlay.lua types
-- GitPort.facts and LocalGitPort.facts; Session.for_dir adds the repository choice and default branch.
--
-- `version(cwd, timeouts, cb)`, beside the port, reads git's own version (the health check) through
-- gitcmd.version: it needs no repository, so it is bound to none.

local async = require("lookout.async")
local git_parse = require("lookout.core.git_parse")
local gitcmd = require("lookout.core.gitcmd")
local hunks = require("lookout.core.hunks")
local path = require("lookout.core.path")
local paths = require("lookout.shell.paths")
local process = require("lookout.shell.process")
local result = require("lookout.core.result")

local M = {}

local local_failed, exit_detail, on_success = git_parse.local_failed, git_parse.exit_detail, git_parse.on_success

---@param v any
---@return boolean
local function is_lines(v)
  return vim.islist(v) and vim.iter(v):all(function(line)
    return type(line) == "string"
  end)
end

-- Shell ------------------------------------------------------------------------------------------------

---A directory's real path; the path itself when it does not resolve (a worktree already deleted).
---@param dir string
---@return string
local function real(dir)
  return vim.uv.fs_realpath(dir) or dir
end

---Whether git, refusing `dir`, found no work tree holding it: no `.git` in `dir` or above it (git's
---"not a git repository"), or `dir` inside the `.git` it found (a git directory, where git says the
---operation must be run in a work tree). Read from the file system because git's messages are localized.
---@param dir string
---@return boolean
local function in_no_work_tree(dir)
  local abs = paths.absolute(dir)
  local root = vim.fs.root(abs, ".git")
  return root == nil or paths.within(root .. "/.git", abs)
end

---@class lookout.GitTimeouts
---@field fetch_ms integer  a `git fetch`
---@field git_ms integer    every other git command

---Raises unless `timeouts[key]` is a positive integer: a malformed timeout is the caller's bug.
---@param fn string  the function checked, for the message
---@param timeouts any
---@param key string
local function check_ms(fn, timeouts, key)
  local ms = type(timeouts) == "table" and timeouts[key]
  assert(type(ms) == "number" and ms > 0 and ms == math.floor(ms), fn .. ": timeouts." .. key .. " must be a positive integer")
end

---@param fn string
---@param cwd any
local function check_cwd(fn, cwd)
  assert(type(cwd) == "string" and cwd ~= "", fn .. ": cwd must be a directory path")
end

---The timeout `cmd` is armed with, by its kind.
---@param timeouts lookout.GitTimeouts  only git_ms is read for a "local" command
---@param cmd lookout.GitCmd
---@return integer
local function limit(timeouts, cmd)
  return cmd.kind == "fetch" and timeouts.fetch_ms or timeouts.git_ms
end

---Starts a gitcmd command in `cwd` armed with its kind's timeout. Answers process's answer as it is, or a
---refusal, before any process runs. `ended` reads a timeout from the answer.
---@param cwd string
---@param timeouts lookout.GitTimeouts
---@param op string  the port method, for the ring log and the error
---@param built lookout.Result<lookout.GitCmd>
---@param stdin string?
---@return fun(cb: lookout.Callback<lookout.ProcessOutput>)
local function start(cwd, timeouts, op, built, stdin)
  return function(cb)
    if not built.ok then
      return cb(built)
    end
    local cmd = built.value --[[@as lookout.GitCmd]]
    process.run({
      exe = "git",
      argv = cmd.argv,
      cwd = cwd,
      stdin = stdin,
      timeout_ms = limit(timeouts, cmd),
      op = op,
      answers = cmd.answers,
    }, cb)
  end
end

---What `start` of `built` answered, a timeout as the error it is: the output of a process that ended by
---itself, whatever its exit status, else an error. Called in the flow, not in process's callback, where a
---defect would leave the flow waiting.
---@param timeouts lookout.GitTimeouts
---@param op string
---@param built lookout.Result<lookout.GitCmd>
---@param r lookout.Result<lookout.ProcessOutput>
---@return lookout.Result<lookout.ProcessOutput>
local function ended(timeouts, op, built, r)
  if built.ok and r.ok and r.value.timed_out then
    return git_parse.timed_out(op, built.value.kind, limit(timeouts, built.value))
  end
  return r
end

---The version git reports (`git version X.Y.Z ...`, vendor suffixes after it), its X.Y.Z parsed into a
---vim.Version. Run in `cwd`, which no repository needs to hold, under timeouts.git_ms. A failing exit, a
---timeout or a report naming no X.Y.Z that parses is local_failed{op = "version"}. A malformed argument is
---the caller's bug, raised here.
---@param cwd string
---@param timeouts { git_ms: integer }
---@param cb lookout.Callback<vim.Version>
function M.version(cwd, timeouts, cb)
  check_cwd("git.version", cwd)
  check_ms("git.version", timeouts, "git_ms")
  async.effect("version", function()
    local built = gitcmd.version()
    local r = ended(timeouts, "version", built, async.await(start(cwd, timeouts, "version", built)))
    return r.ok and git_parse.version(r.value, vim.version.parse) or r
  end, cb, { log = function() end }) -- the health check's: no Session, so no log; its report names the defect
end

---Where a port reports what core/hunks.parse read but could not show: called only with a non-empty
---list, with the op that read them (setup: the log ring, as gh's on_dropped). A section naming no path
---is left out of the answer, never partly trusted; a hunk cut short keeps the lines it has, and an
---unreadable `@@` line or a line no hunk holds is skipped, its file kept.
---@alias lookout.GitOnDropped fun(op: string, dropped: lookout.hunks.Dropped[])

---The GitPort over the repository holding `cwd`, each command armed with its kind's timeout
---(lookout.Timeouts carries both), reporting what a diff read dropped to `on_dropped` and a defect in a method,
---with its traceback, to `log`. A malformed argument is the caller's bug, raised here.
---@param cwd string
---@param timeouts lookout.GitTimeouts
---@param on_dropped lookout.GitOnDropped
---@param log fun(line: string)
---@return lookout.GitPort
function M.new(cwd, timeouts, on_dropped, log)
  check_cwd("git.new", cwd)
  check_ms("git.new", timeouts, "fetch_ms")
  check_ms("git.new", timeouts, "git_ms")
  assert(vim.is_callable(on_dropped), "git.new: on_dropped must be a function")
  assert(type(log) == "function", "git.new: log must be a function")

  ---Runs `fn` as the flow of the port's method `op`, answering `cb` with what it returns.
  ---@generic T
  ---@param op string
  ---@param fn fun(): lookout.Result<T>
  ---@param cb lookout.Callback<T>
  local function flow(op, fn, cb)
    async.effect(op, fn, cb, { log = log })
  end

  ---`start` in this port's directory, armed with its timeouts.
  ---@param op string
  ---@param built lookout.Result<lookout.GitCmd>
  ---@param stdin string?
  ---@return fun(cb: lookout.Callback<lookout.ProcessOutput>)
  local function begin(op, built, stdin)
    return start(cwd, timeouts, op, built, stdin)
  end

  ---`begin`, awaited inside a flow, as `ended` reads it.
  ---@return lookout.Result<lookout.ProcessOutput>
  local function run(op, built, stdin)
    return ended(timeouts, op, built, async.await(begin(op, built, stdin)))
  end

  ---The first of `shas` the repository lacks as a commit (nil: it has them all), asking git for each in
  ---turn; a probe git could not answer (a timeout, a refusal) is that probe's failure.
  ---@param op string
  ---@param shas string[]
  ---@return lookout.Result<lookout.Sha?>
  local function first_missing(op, shas)
    for _, sha in ipairs(shas) do
      local probe = run(op, gitcmd.rev_parse({ kind = "full", sha = sha }))
      local missing = probe.ok and git_parse.missing_commit(op, sha, probe.value) or probe
      if not missing.ok or missing.value then
        return missing
      end
    end
    return result.ok(nil)
  end

  ---A failed object read: object_missing when the repository lacks one of `shas`, else `otherwise`, the
  ---read's own failure (also when a probe could not tell: the read failed either way).
  ---@param op string
  ---@param shas string[]
  ---@param otherwise lookout.Err
  ---@return lookout.Err
  local function missing_or(op, shas, otherwise)
    local missing = first_missing(op, shas)
    return missing.ok and missing.value and git_parse.object_missing(missing.value) or otherwise
  end

  ---Runs a read naming the commits `shas` (none for a read of no object). `decode` answers the run's
  ---value, or nil for an exit that is a failure: object_missing when the repository lacks one of `shas`,
  ---else local_failed.
  ---@param op string
  ---@param shas string[]
  ---@param built lookout.Result<lookout.GitCmd>
  ---@param decode fun(out: lookout.ProcessOutput): lookout.Result?
  ---@param stdin string?
  ---@return lookout.Result
  local function read(op, shas, built, decode, stdin)
    local r = run(op, built, stdin)
    if not r.ok then
      return r
    end
    return decode(r.value) or missing_or(op, shas, local_failed(op, exit_detail(r.value)))
  end

  ---Runs a command whose only answer is its exit; a failing exit is `failure(detail, stderr)`.
  ---@param op string
  ---@param built lookout.Result<lookout.GitCmd>
  ---@param failure fun(detail: string, stderr: string): lookout.Err
  ---@return lookout.Result<nil>
  local function effect(op, built, failure)
    local r = run(op, built)
    if not r.ok then
      return r
    end
    local out = r.value ---@type lookout.ProcessOutput
    return out.code == 0 and result.ok(nil) or failure(exit_detail(out), out.stderr)
  end

  ---The checkout's toplevel and common directory, real paths; nil when git finds no work tree holding
  ---`cwd`. Any other refusal is local_failed with git's exit.
  ---@param op string
  ---@return lookout.Result<{ toplevel: string, common_dir: string }?>
  local function locate(op)
    local r = run(op, gitcmd.facts("paths"))
    if not r.ok then
      return r
    elseif r.value.code ~= 0 then
      return in_no_work_tree(cwd) and result.ok(nil) or local_failed(op, exit_detail(r.value))
    end
    local named = git_parse.parse_paths(r.value.stdout)
    return named.ok and result.ok({ toplevel = real(named.value.toplevel), common_dir = real(named.value.common_dir) }) or named
  end

  ---The git common directory, under which the private worktrees lie.
  ---@param op string
  ---@return lookout.Result<string>
  local function common_dir(op)
    local where = locate(op)
    if not where.ok then
      return where
    elseif not where.value then
      return local_failed(op, cwd .. " is not inside a git work tree")
    end
    return result.ok(where.value.common_dir)
  end

  ---The refs under `prefix`, or the one it names in full.
  ---@param op string
  ---@param prefix string
  ---@return lookout.Result<lookout.RefEntry[]>
  local function refs(op, prefix)
    return read(op, {}, gitcmd.list_refs(prefix), on_success(function(stdout)
      return git_parse.parse_refs(op, stdout)
    end))
  end

  ---The oid `ref` points at, or nil when it does not exist.
  ---@param op string
  ---@param ref string
  ---@return lookout.Result<lookout.Sha?>
  local function ref_value(op, ref)
    local entries = refs(op, ref)
    if not entries.ok then
      return entries
    end
    local entry = vim.iter(entries.value):find(function(e)
      return e.ref == ref
    end)
    return result.ok(entry and entry.oid)
  end

  ---@type lookout.GitPort
  local port = {}

  ---@param cb lookout.Callback<lookout.GitFacts>
  function port.facts(cb)
    flow("facts", function()
      local stat = vim.uv.fs_stat(cwd)
      if not (stat and stat.type == "directory") then
        return result.err({ kind = "not_git_repo", cwd = cwd })
      end
      local where = locate("facts")
      if not where.ok then
        return where
      elseif not where.value then
        return result.err({ kind = "not_git_repo", cwd = cwd })
      end
      local reads = {
        gitcmd.facts("head"),
        gitcmd.rev_parse({ kind = "short", rev = "HEAD" }),
        gitcmd.facts("remotes"),
        gitcmd.facts("remote_heads"),
      }
      local starts = {} ---@type (fun(cb: lookout.Callback<lookout.ProcessOutput>))[]
      for i, built in ipairs(reads) do
        starts[i] = begin("facts", built)
      end
      local outs = async.all(starts)
      for i, r in ipairs(outs) do
        local out = ended(timeouts, "facts", reads[i], r)
        if not out.ok then
          return out
        end
      end
      local state = git_parse.head_and_remotes({
        symbolic = outs[1].value,
        resolved = outs[2].value,
        remotes = outs[3].value,
        remote_heads = outs[4].value,
      })
      if not state.ok then
        return state
      end
      local read = state.value --[[@as { head: lookout.HeadState, remotes: lookout.GitRemote[], remote_heads: table<string, string> }]]
      return result.ok({
        toplevel = where.value.toplevel,
        common_dir = where.value.common_dir,
        head = read.head,
        remotes = read.remotes,
        remote_heads = read.remote_heads,
      })
    end, cb)
  end

  function port.fetch(remote, specs, cb)
    flow("fetch", function()
      return effect("fetch", gitcmd.fetch(remote, specs), function(detail, stderr)
        return git_parse.fetch_failed("fetch", detail, git_parse.git_login(stderr))
      end)
    end, cb)
  end

  ---Deletes `ref` if it is at `old`; a ref already gone is deleted.
  function port.delete_ref(ref, old, cb)
    flow("delete_ref", function()
      local r = run("delete_ref", gitcmd.delete_ref(ref, old))
      if not r.ok then
        return r
      elseif r.value.code == 0 then
        return result.ok(nil)
      end
      local now = ref_value("delete_ref", ref)
      if not now.ok then
        return now
      end
      return now.value == nil and result.ok(nil) or local_failed("delete_ref", exit_detail(r.value))
    end, cb)
  end

  function port.update_ref(ref, new, old, cb)
    flow("update_ref", function()
      local r = run("update_ref", gitcmd.update_ref(ref, new, old))
      if not r.ok then
        return r
      elseif r.value.code == 0 then
        return result.ok({ moved = true })
      end
      local now = ref_value("update_ref", ref)
      if not now.ok then
        return now
      elseif now.value ~= (old and old:lower()) then
        return result.ok({ moved = false, now = now.value })
      end
      return local_failed("update_ref", exit_detail(r.value))
    end, cb)
  end

  function port.read_ref(ref, cb)
    flow("read_ref", function()
      return ref_value("read_ref", ref)
    end, cb)
  end

  ---Resolves a revision as `:Review` takes one (AD-8): a full id, other hex, or a ref name.
  function port.resolve_rev(rev, cb)
    flow("resolve_rev", function()
      local parsed = path.rev_arg(rev)
      if not parsed.ok then
        return local_failed("resolve_rev", parsed.error.detail)
      end
      return read("resolve_rev", {}, gitcmd.rev_parse(parsed.value), function(out)
        return git_parse.resolved(rev, out)
      end)
    end, cb)
  end

  function port.list_refs(prefix, cb)
    flow("list_refs", function()
      return refs("list_refs", prefix)
    end, cb)
  end

  function port.merge_base(a, b, cb)
    flow("merge_base", function()
      return read("merge_base", { a, b }, gitcmd.merge_base(a, b), on_success(function(stdout)
        return git_parse.sha_line("merge_base", stdout)
      end))
    end, cb)
  end

  function port.diff(base, head, paths, context, cb)
    flow("diff", function()
      return read("diff", { base, head }, gitcmd.diff(base, head, paths, context), on_success(function(stdout)
        local files, dropped = hunks.parse(stdout)
        if #dropped > 0 then
          on_dropped("diff", dropped)
        end
        return result.ok(files)
      end))
    end, cb)
  end

  function port.diff_files(base, head, cb)
    flow("diff_files", function()
      return read("diff_files", { base, head }, gitcmd.diff_files(base, head), on_success(git_parse.raw_changes(head == nil)))
    end, cb)
  end

  function port.show(rev, file, cb)
    flow("show", function()
      return read("show", { rev }, gitcmd.show(rev, file), on_success(git_parse.parse_lines))
    end, cb)
  end

  function port.rev_list_count(a, b, cb)
    flow("rev_list_count", function()
      return read("rev_list_count", { a, b }, gitcmd.rev_list_count(a, b), on_success(git_parse.parse_count))
    end, cb)
  end

  function port.is_ancestor(a, b, cb)
    flow("is_ancestor", function()
      return read("is_ancestor", { a, b }, gitcmd.is_ancestor(a, b), git_parse.ancestry)
    end, cb)
  end

  function port.log(range, opts, cb)
    flow("log", function()
      local shas = type(range) == "string" and vim.split(range, "..", { plain = true }) or {}
      return read("log", shas, gitcmd.log(range, opts), on_success(git_parse.parse_log))
    end, cb)
  end

  ---Porcelain blame of one line at `rev`, or of the working tree with `with_contents` (the buffer's
  ---lines) in place of the file.
  function port.blame_line(rev, file, line, with_contents, cb)
    flow("blame_line", function()
      if with_contents ~= nil and not is_lines(with_contents) then
        return local_failed("blame_line", "with_contents: not a list of lines: " .. vim.inspect(with_contents))
      end
      local stdin = with_contents and (table.concat(with_contents, "\n") .. "\n")
      local built = gitcmd.blame_line(rev, file, line, with_contents ~= nil)
      return read("blame_line", { rev }, built, on_success(git_parse.parse_lines), stdin)
    end, cb)
  end

  ---No paths, no marks. git reads the attributes of a commit it lacks as unspecified, without failing,
  ---so the commit is asked for first, and a probe that fails answers its failure: no read without it.
  function port.check_attr(source, paths, cb)
    flow("check_attr", function()
      if type(paths) == "table" and next(paths) == nil then
        return result.ok({})
      end
      local built = gitcmd.check_attr(source, paths)
      if not built.ok then
        return built
      end
      local absent = first_missing("check_attr", { source })
      if not absent.ok then
        return absent
      elseif absent.value then
        return git_parse.object_missing(absent.value)
      end
      return read("check_attr", { source }, built, on_success(git_parse.parse_generated))
    end, cb)
  end

  function port.worktree_add(dir, oid, cb)
    flow("worktree_add", function()
      local common = common_dir("worktree_add")
      if not common.ok then
        return common
      end
      local r = run("worktree_add", gitcmd.worktree_add(common.value, dir, oid))
      if not r.ok then
        return r
      elseif r.value.code == 0 then
        return result.ok(nil)
      end
      return missing_or("worktree_add", { oid }, result.err({ kind = "worktree_failed", detail = exit_detail(r.value) }))
    end, cb)
  end

  ---Removes a clean private checkout; git refuses a dirty one (worktree_failed).
  function port.worktree_remove(dir, cb)
    flow("worktree_remove", function()
      local common = common_dir("worktree_remove")
      if not common.ok then
        return common
      end
      return effect("worktree_remove", gitcmd.worktree_remove(common.value, dir), function(detail)
        return result.err({ kind = "worktree_failed", detail = detail })
      end)
    end, cb)
  end

  ---Every worktree of the repository, its directory a real path.
  function port.worktree_list(cb)
    flow("worktree_list", function()
      return read("worktree_list", {}, gitcmd.worktree_list(), on_success(function(stdout)
        local entries = git_parse.parse_worktrees(stdout)
        if entries.ok then
          for _, e in ipairs(entries.value) do
            e.dir = real(e.dir)
          end
        end
        return entries
      end))
    end, cb)
  end

  ---Whether the private checkout at `dir` holds anything git would not have again: a change, an untracked file,
  ---an ignored one.
  function port.worktree_state(dir, cb)
    flow("worktree_state", function()
      local common = common_dir("worktree_state")
      if not common.ok then
        return common
      end
      return read("worktree_state", {}, gitcmd.status_porcelain(common.value, dir), on_success(git_parse.parse_worktree_state))
    end, cb)
  end

  ---Whether a branch, a tag, a remote-tracking or a lookout ref holds the commit, so that it outlives a
  ---worktree standing on it.
  function port.on_a_ref(oid, cb)
    flow("on_a_ref", function()
      return read("on_a_ref", { oid }, gitcmd.off_refs(oid), on_success(function(stdout)
        return result.ok(stdout == "")
      end))
    end, cb)
  end

  ---The blob id of `body`; writes no object.
  function port.hash_object(body, cb)
    flow("hash_object", function()
      if type(body) ~= "string" then
        return local_failed("hash_object", "not text: " .. vim.inspect(body))
      end
      return read("hash_object", {}, gitcmd.hash_object_stdin(), on_success(function(stdout)
        return git_parse.sha_line("hash_object", stdout)
      end), body)
    end, cb)
  end

  return port
end

return M
