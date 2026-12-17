-- shell/git: the GitPort adapter (AD-8, AD-22, NFR-022), the anti-corruption layer between git and
-- lookout. The only file that passes exe = "git" to shell/process.lua, and it runs only argv that
-- core/gitcmd builds. `new(cwd, timeouts, on_dropped)` binds a port to one directory; every method
-- answers its callback exactly once with a lookout.Result, and none raises. A `diff --git` section
-- core/hunks cannot read (one naming no path) is left out of diff's answer and reported to on_dropped
-- with the op that read it: its section number, header line and reason, never its body.
--
-- What a call answers:
--   * gitcmd refuses an argument → gitcmd's local_failed{op = "gitcmd.<op>"}, before any process runs;
--   * the process could not run → process's error, as it answered it;
--   * git finds no work tree holding cwd → not_git_repo from facts, local_failed{op} from the methods
--     that need the common directory (worktree_add, worktree_remove, is_clean). Whether it found one is
--     read from the file system (no `.git` in cwd or above it, or cwd inside the `.git` git found), not
--     from git's message, which is localized. Any other refusal of the repository (safe.directory, a
--     repository git cannot read) → local_failed{op} carrying git's exit;
--   * a `git fetch` past timeouts.fetch_ms → fetch_failed{from = "remote", op = "fetch"}, any other
--     command past timeouts.git_ms → local_failed{op}; either detail names the timeout. A timeout is
--     never a missing object (FR-074);
--   * an object read (merge_base, diff, diff_files, show, rev_list_count, is_ancestor, log, blame_line,
--     check_attr, worktree_add) git refuses → object_missing{sha} when the repository lacks a commit
--     the call named, decided by asking git for each one (`rev-parse --verify`: its messages are
--     localized and `show` says the same for a missing commit as for a missing path), else
--     local_failed{op} (worktree_failed for worktree_add), also when a probe itself fails. check_attr
--     probes before it reads, and answers a probe that fails as that failure. The refetch is the
--     ObjectStore's (AD-22);
--   * any other exit git reports as a failure → local_failed{op} (worktree_failed for the private
--     checkouts), the detail carrying the exit status and a cleaned excerpt of git's stderr;
--   * output that does not parse into the method's typed answer → local_failed{op}.
--
-- facts answers lookout.GitFacts, the part git alone can report, as types/overlay.lua types
-- GitPort.facts and LocalGitPort.facts; Session.for_dir adds the repository choice and default branch.
--
-- `version(cwd, timeouts, cb)`, beside the port, reads git's own version (the health check) through
-- gitcmd.version: it needs no repository, so it is bound to none.

local async = require("lookout.async")
local generated = require("lookout.core.generated")
local gitcmd = require("lookout.core.gitcmd")
local hunks = require("lookout.core.hunks")
local path = require("lookout.core.path")
local paths = require("lookout.shell.paths")
local process = require("lookout.shell.process")
local result = require("lookout.core.result")
local text = require("lookout.core.text")

local M = {}

local DETAIL_CHARS = 200
local LOG_FIELDS = 6 -- sha, parents, commit time, author, subject, body: gitcmd's log format

---What a raw diff record's status letter answers as a lookout.FileStatus. A type change (T) and an unmerged path (U,
---a working-tree diff during a conflict) changed content in place, so they answer "M".
---@type table<string, lookout.FileStatus>
local STATUS = { A = "A", M = "M", D = "D", R = "R", C = "C", T = "M", U = "M" }

-- Pure: errors ----------------------------------------------------------------------------------------

---@param op string
---@param detail string
---@return lookout.Err
local function local_failed(op, detail)
  return result.err({ kind = "local_failed", op = op, detail = detail })
end

---@param op string
---@param what string  what did not parse
---@return lookout.Err
local function unexpected(op, what)
  return local_failed(op, "unexpected git output: " .. what)
end

---@param op string
---@param detail string
---@return lookout.Err
local function fetch_failed(op, detail)
  return result.err({ kind = "fetch_failed", from = "remote", op = op, detail = detail })
end

---@param op string
---@param kind lookout.GitCmdKind
---@param ms integer
---@return lookout.Err
local function timed_out(op, kind, ms)
  local detail = ("timed out after %d ms"):format(ms)
  if kind == "fetch" then
    return fetch_failed(op, detail)
  end
  return local_failed(op, detail)
end

---@param sha lookout.Sha
---@return lookout.Err
local function object_missing(sha)
  return result.err({ kind = "object_missing", sha = sha })
end

---git's exit status and what it said, cleaned to one line of at most DETAIL_CHARS characters.
---@param out lookout.ProcessOutput
---@return string
local function exit_detail(out)
  local said = text.single_line(text.sanitize(out.stderr))
  if vim.fn.strchars(said) > DETAIL_CHARS then
    said = vim.fn.strcharpart(said, 0, DETAIL_CHARS - 1) .. "…"
  end
  local status = ("git exited %d"):format(out.code)
  return said == "" and status or (status .. ": " .. said)
end

-- Pure: git's output, parsed ---------------------------------------------------------------------------

---Lines without their LF or CRLF ending (as core/hunks reads them); a last line without one is kept.
---@param stdout string
---@return string[]
local function lines_of(stdout)
  local out = vim.split(stdout, "\n", { plain = true })
  if out[#out] == "" then
    out[#out] = nil
  end
  for i, line in ipairs(out) do
    out[i] = (line:gsub("\r$", ""))
  end
  return out
end

---Output that is text: its lines, as `lines_of` reads them.
---@param stdout string
---@return lookout.Result<string[]>
local function parse_lines(stdout)
  return result.ok(lines_of(stdout))
end

---NUL-terminated fields (-z output).
---@param stdout string
---@return string[]
local function nul_fields(stdout)
  local out = vim.split(stdout, "\0", { plain = true })
  if out[#out] == "" then
    out[#out] = nil
  end
  return out
end

---Parses every element of `list` with `parse`; the first that fails refuses the whole list as `op`'s.
---@generic T
---@param op string
---@param list any[]
---@param parse fun(v: any): lookout.Result<T>
---@return lookout.Result<T[]>
local function parse_all(op, list, parse)
  local out = {}
  for i, v in ipairs(list) do
    local r = parse(v)
    if not r.ok then
      return unexpected(op, r.error.detail)
    end
    out[i] = r.value
  end
  return result.ok(out)
end

---One object id on a line of its own.
---@param op string
---@param stdout string
---@return lookout.Result<lookout.Sha>
local function sha_line(op, stdout)
  local r = path.sha(vim.trim(stdout))
  return r.ok and r or unexpected(op, r.error.detail)
end

---`rev-parse --show-toplevel --git-common-dir`: two absolute paths.
---@param stdout string
---@return lookout.Result<{ toplevel: string, common_dir: string }>
local function parse_paths(stdout)
  local lines = lines_of(stdout)
  if #lines ~= 2 or lines[1]:sub(1, 1) ~= "/" or lines[2]:sub(1, 1) ~= "/" then
    return unexpected("facts", "not a toplevel and a common directory: " .. vim.inspect(lines))
  end
  return result.ok({ toplevel = lines[1], common_dir = lines[2] })
end

---Where HEAD is, from `symbolic-ref --quiet HEAD` (exit 1: detached) and `rev-parse HEAD^{commit}`
---(exit 1: no commit).
---@param symbolic lookout.ProcessOutput
---@param resolved lookout.ProcessOutput
---@return lookout.Result<lookout.HeadState>
local function head_state(symbolic, resolved)
  for _, out in ipairs({ symbolic, resolved }) do
    if out.code ~= 0 and out.code ~= 1 then
      return local_failed("facts", exit_detail(out))
    end
  end
  local branch = symbolic.code == 0 and (vim.trim(symbolic.stdout):gsub("^refs/heads/", "")) or nil
  if resolved.code == 1 then
    if not branch then
      return unexpected("facts", "HEAD names neither a branch nor a commit")
    end
    return result.ok({ kind = "unborn", name = branch })
  end
  local oid = sha_line("facts", resolved.stdout)
  if not oid.ok then
    return oid
  elseif branch then
    return result.ok({ kind = "branch", name = branch, oid = oid.value })
  end
  return result.ok({ kind = "detached", oid = oid.value })
end

---`config --null --get-regexp ^remote\..*\.url$`: "remote.<name>.url\n<url>" records, in config order.
---A remote with several URLs is answered with its first, the one git fetches from.
---@param stdout string
---@return lookout.Result<lookout.GitRemote[]>
local function parse_remotes(stdout)
  local remotes, seen = {}, {}
  for _, record in ipairs(nul_fields(stdout)) do
    local name, url = record:match("^remote%.(.+)%.url\n(.*)$")
    if not name then
      return unexpected("facts", "not a remote URL: " .. record)
    elseif not seen[name] then
      seen[name] = true
      remotes[#remotes + 1] = { name = name, url = url }
    end
  end
  return result.ok(remotes)
end

---`for-each-ref --format=%(refname)%00%(symref) refs/remotes/*/HEAD`: remote name → the branch its
---tracking HEAD names. A HEAD that is not a symbolic ref names none.
---@param stdout string
---@return lookout.Result<table<string, string>>
local function parse_remote_heads(stdout)
  local heads = {}
  for _, line in ipairs(lines_of(stdout)) do
    local remote, target = line:match("^refs/remotes/(.+)/HEAD%z(.*)$")
    if not remote then
      return unexpected("facts", "not a remote HEAD: " .. line)
    end
    heads[remote] = target:match("^refs/remotes/" .. vim.pesc(remote) .. "/(.+)$")
  end
  return result.ok(heads)
end

---`for-each-ref --format=%(objectname) %(refname)`.
---@param op string
---@param stdout string
---@return lookout.Result<lookout.RefEntry[]>
local function parse_refs(op, stdout)
  return parse_all(op, lines_of(stdout), function(line)
    local oid, ref = line:match("^(%x+) (refs/%S+)$")
    local sha = path.sha(oid)
    return sha.ok and result.ok({ ref = ref, oid = sha.value }) or sha
  end)
end

---`diff --raw --no-abbrev -z --find-renames --find-copies`: per change a header field
---":<mode> <mode> <id> <id> <status>", then one path, or two (from, to) for a rename or a copy.
---The head side's id is the file's blob at head. A zero id names none (a deleted file, an unmerged
---path), and against the working tree (`worktree`) no id is answered: git hashes only a file whose
---stat matches the index, so its ids would name some unsaved files and not others.
---@param worktree boolean  head is the working tree
---@return fun(stdout: string): lookout.Result<lookout.FileChange[]>
local function raw_changes(worktree)
  return function(stdout)
    local fields, changes, i = nul_fields(stdout), {}, 1
    while i <= #fields do
      local id, letter = fields[i]:match("^:%d+ %d+ %x+ (%x+) (%u)%d*$")
      local status = STATUS[letter]
      local moved = status == "R" or status == "C"
      local from, to = fields[i + 1], fields[i + (moved and 2 or 1)]
      if not status or to == nil then
        return unexpected("diff_files", "not a raw diff record: " .. vim.inspect(vim.list_slice(fields, i, i + 2)))
      end
      local blob = path.sha(id)
      if not blob.ok then
        return unexpected("diff_files", blob.error.detail)
      end
      local paths = parse_all("diff_files", moved and { to, from } or { to }, path.repo_path)
      if not paths.ok then
        return paths
      end
      changes[#changes + 1] = {
        path = paths.value[1],
        previous_path = paths.value[2],
        status = status,
        blob = not (worktree or blob.value:find("^0+$")) and blob.value or nil,
      }
      i = i + (moved and 3 or 2)
    end
    return result.ok(changes)
  end
end

---`log -z` in gitcmd's format: LOG_FIELDS NUL-terminated fields per commit, newest first.
---@param stdout string
---@return lookout.Result<lookout.LogCommit[]>
local function parse_log(stdout)
  local fields = nul_fields(stdout)
  if #fields % LOG_FIELDS ~= 0 then
    return unexpected("log", ("%d fields, not %d per commit"):format(#fields, LOG_FIELDS))
  end
  local commits = {}
  for i = 1, #fields, LOG_FIELDS do
    local sha = path.sha(fields[i])
    local parents = parse_all("log", vim.split(fields[i + 1], " ", { trimempty = true }), path.sha)
    local at = fields[i + 2]:find("^%d+$") and tonumber(fields[i + 2])
    if not sha.ok then
      return unexpected("log", sha.error.detail)
    elseif not parents.ok then
      return parents
    elseif not at then
      return unexpected("log", "not a commit time: " .. fields[i + 2])
    end
    commits[#commits + 1] = {
      sha = sha.value,
      parents = parents.value,
      at = at,
      author = fields[i + 3],
      subject = fields[i + 4],
      body = fields[i + 5],
    }
  end
  return result.ok(commits)
end

---`worktree list --porcelain -z`: per worktree, "worktree <dir>", then attribute fields ("HEAD <oid>",
---"branch ...", "detached", "bare", ...), then an empty field. An unborn HEAD is all zeros: no head.
---@param stdout string
---@return lookout.Result<lookout.WorktreeEntry[]>
local function parse_worktrees(stdout)
  local entries, current = {}, nil
  for _, field in ipairs(nul_fields(stdout)) do
    local dir = field:match("^worktree (.+)$")
    local oid = field:match("^HEAD (%x+)$")
    if dir then
      current = { dir = dir }
      entries[#entries + 1] = current
    elseif not current then
      return unexpected("worktree_list", "a field before the first worktree: " .. field)
    elseif field == "" then
      current = nil
    elseif oid and not oid:find("^0+$") then
      local sha = path.sha(oid)
      if not sha.ok then
        return unexpected("worktree_list", sha.error.detail)
      end
      current.head = sha.value
    end
  end
  return result.ok(entries)
end

---check-attr's marks as GitPort answers them: true for generated, false for not generated, and no
---entry for a path with no mark.
---@param stdout string
---@return lookout.Result<table<lookout.RepoPath, boolean>>
local function parse_generated(stdout)
  local marks = generated.parse_check_attr(stdout)
  if not marks.ok then
    return marks
  end
  local out = {}
  for p, mark in pairs(marks.value) do
    out[p] = mark == "generated"
  end
  return result.ok(out)
end

---A decoder of a run that exited 0, through `parse` of its stdout; nil for any other exit.
---@param parse fun(stdout: string): lookout.Result
---@return fun(out: lookout.ProcessOutput): lookout.Result?
local function on_success(parse)
  return function(out)
    return out.code == 0 and parse(out.stdout) or nil
  end
end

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

---Runs `fn` as an async flow and answers `cb` with what it returns.
---@param cb lookout.Callback<any>
---@param fn fun(): lookout.Result
local function flow(cb, fn)
  async.run(function()
    cb(fn())
  end)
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

---Starts a gitcmd command in `cwd` armed with its kind's timeout. Answers the output of a process that
---ended by itself, whatever its exit status; a refusal, a run that could not start, or a timeout as an
---error.
---@param cwd string
---@param timeouts lookout.GitTimeouts  only git_ms is read for a "local" command
---@param op string  the port method, for the ring log and the error
---@param built lookout.Result<lookout.GitCmd>
---@param stdin string?
---@return fun(cb: lookout.Callback<lookout.ProcessOutput>)
local function start(cwd, timeouts, op, built, stdin)
  return function(cb)
    if not built.ok then
      return cb(built)
    end
    local cmd = built.value
    local ms = cmd.kind == "fetch" and timeouts.fetch_ms or timeouts.git_ms
    process.run({ exe = "git", argv = cmd.argv, cwd = cwd, stdin = stdin, timeout_ms = ms, op = op }, function(r)
      cb(r.ok and r.value.timed_out and timed_out(op, cmd.kind, ms) or r)
    end)
  end
end

---The version git reports (`git version X.Y.Z ...`, vendor suffixes after it), its X.Y.Z parsed into a
---vim.Version. Run in `cwd`, which no repository needs to hold, under timeouts.git_ms. A failing exit, a
---timeout or a report naming no X.Y.Z is local_failed{op = "version"}. A malformed argument is the
---caller's bug, raised here.
---@param cwd string
---@param timeouts { git_ms: integer }
---@param cb lookout.Callback<vim.Version>
function M.version(cwd, timeouts, cb)
  check_cwd("git.version", cwd)
  check_ms("git.version", timeouts, "git_ms")
  flow(cb, function()
    local r = async.await(start(cwd, timeouts, "version", gitcmd.version()))
    if not r.ok then
      return r
    elseif r.value.code ~= 0 then
      return local_failed("version", exit_detail(r.value))
    end
    local named = r.value.stdout:match("^git version (%d+%.%d+%.%d+)%f[^%d]")
    local version = named and vim.version.parse(named, { strict = true })
    return version and result.ok(version) or unexpected("version", "not git's version: " .. vim.inspect(r.value.stdout))
  end)
end

---Where a port reports what core/hunks.parse read but could not show: called only with a non-empty
---list, with the op that read them (setup: the log ring, as gh's on_dropped). A section naming no path
---is left out of the answer, never partly trusted; a hunk cut short keeps the lines it has, and an
---unreadable `@@` line or a line no hunk holds is skipped, its file kept.
---@alias lookout.GitOnDropped fun(op: string, dropped: lookout.hunks.Dropped[])

---The GitPort over the repository holding `cwd`, each command armed with its kind's timeout
---(lookout.Timeouts carries both), reporting what a diff read dropped to `on_dropped`. A malformed
---argument is the caller's bug, raised here.
---@param cwd string
---@param timeouts lookout.GitTimeouts
---@param on_dropped lookout.GitOnDropped
---@return lookout.GitPort
function M.new(cwd, timeouts, on_dropped)
  check_cwd("git.new", cwd)
  check_ms("git.new", timeouts, "fetch_ms")
  check_ms("git.new", timeouts, "git_ms")
  assert(vim.is_callable(on_dropped), "git.new: on_dropped must be a function")

  ---`start` in this port's directory, armed with its timeouts.
  ---@param op string
  ---@param built lookout.Result<lookout.GitCmd>
  ---@param stdin string?
  ---@return fun(cb: lookout.Callback<lookout.ProcessOutput>)
  local function begin(op, built, stdin)
    return start(cwd, timeouts, op, built, stdin)
  end

  ---`begin`, awaited inside a flow.
  ---@return lookout.Result<lookout.ProcessOutput>
  local function run(op, built, stdin)
    return async.await(begin(op, built, stdin))
  end

  ---The first of `shas` the repository lacks as a commit (nil: it has them all), asking git for each in
  ---turn; a probe git could not answer (a timeout, a refusal) is that probe's failure.
  ---@param op string
  ---@param shas string[]
  ---@return lookout.Result<lookout.Sha?>
  local function first_missing(op, shas)
    for _, sha in ipairs(shas) do
      local probe = run(op, gitcmd.rev_parse({ kind = "full", sha = sha }))
      if not probe.ok then
        return probe
      elseif probe.value.code == 1 then
        return result.ok(sha:lower())
      elseif probe.value.code ~= 0 then
        return local_failed(op, exit_detail(probe.value))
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
    return missing.ok and missing.value and object_missing(missing.value) or otherwise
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

  ---Runs a command whose only answer is its exit; a failing exit is `failure(detail)`.
  ---@param op string
  ---@param built lookout.Result<lookout.GitCmd>
  ---@param failure fun(detail: string): lookout.Err
  ---@return lookout.Result<nil>
  local function effect(op, built, failure)
    local r = run(op, built)
    if not r.ok then
      return r
    end
    return r.value.code == 0 and result.ok(nil) or failure(exit_detail(r.value))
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
    local paths = parse_paths(r.value.stdout)
    return paths.ok and result.ok({ toplevel = real(paths.value.toplevel), common_dir = real(paths.value.common_dir) }) or paths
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

  ---The oid `ref` points at, or nil when it does not exist.
  ---@param op string
  ---@param ref string
  ---@return lookout.Result<lookout.Sha?>
  local function ref_value(op, ref)
    local entries = read(op, {}, gitcmd.list_refs(ref), on_success(function(stdout)
      return parse_refs(op, stdout)
    end))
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
    flow(cb, function()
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
      local outs = async.all({
        begin("facts", gitcmd.facts("head")),
        begin("facts", gitcmd.rev_parse({ kind = "short", rev = "HEAD" })),
        begin("facts", gitcmd.facts("remotes")),
        begin("facts", gitcmd.facts("remote_heads")),
      })
      for _, r in ipairs(outs) do
        if not r.ok then
          return r
        end
      end
      local symbolic, resolved, remotes_out, heads_out = outs[1].value, outs[2].value, outs[3].value, outs[4].value
      if remotes_out.code > 1 then -- 1: no remote URL configured
        return local_failed("facts", exit_detail(remotes_out))
      elseif heads_out.code ~= 0 then
        return local_failed("facts", exit_detail(heads_out))
      end
      local head, remotes, remote_heads = head_state(symbolic, resolved), parse_remotes(remotes_out.stdout), parse_remote_heads(heads_out.stdout)
      for _, r in ipairs({ head, remotes, remote_heads }) do
        if not r.ok then
          return r
        end
      end
      return result.ok({
        toplevel = where.value.toplevel,
        common_dir = where.value.common_dir,
        head = head.value,
        remotes = remotes.value,
        remote_heads = remote_heads.value,
      })
    end)
  end

  function port.fetch(remote, specs, cb)
    flow(cb, function()
      return effect("fetch", gitcmd.fetch(remote, specs), function(detail)
        return fetch_failed("fetch", detail)
      end)
    end)
  end

  ---Deletes `ref` if it is at `old`; a ref already gone is deleted.
  function port.delete_ref(ref, old, cb)
    flow(cb, function()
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
    end)
  end

  function port.update_ref(ref, new, old, cb)
    flow(cb, function()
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
    end)
  end

  function port.read_ref(ref, cb)
    flow(cb, function()
      return ref_value("read_ref", ref)
    end)
  end

  ---Resolves a revision as `:Review` takes one (AD-8): a full id, other hex, or a ref name.
  function port.resolve_rev(rev, cb)
    flow(cb, function()
      local parsed = path.rev_arg(rev)
      if not parsed.ok then
        return local_failed("resolve_rev", parsed.error.detail)
      end
      return read("resolve_rev", {}, gitcmd.rev_parse(parsed.value), function(out)
        if out.code == 1 then
          return local_failed("resolve_rev", tostring(rev) .. " names no commit")
        end
        return out.code == 0 and sha_line("resolve_rev", out.stdout) or nil
      end)
    end)
  end

  function port.list_refs(prefix, cb)
    flow(cb, function()
      return read("list_refs", {}, gitcmd.list_refs(prefix), on_success(function(stdout)
        return parse_refs("list_refs", stdout)
      end))
    end)
  end

  function port.merge_base(a, b, cb)
    flow(cb, function()
      return read("merge_base", { a, b }, gitcmd.merge_base(a, b), on_success(function(stdout)
        return sha_line("merge_base", stdout)
      end))
    end)
  end

  function port.diff(base, head, paths, context, cb)
    flow(cb, function()
      return read("diff", { base, head }, gitcmd.diff(base, head, paths, context), on_success(function(stdout)
        local files, dropped = hunks.parse(stdout)
        if #dropped > 0 then
          on_dropped("diff", dropped)
        end
        return result.ok(files)
      end))
    end)
  end

  function port.diff_files(base, head, cb)
    flow(cb, function()
      return read("diff_files", { base, head }, gitcmd.diff_files(base, head), on_success(raw_changes(head == nil)))
    end)
  end

  function port.show(rev, file, cb)
    flow(cb, function()
      return read("show", { rev }, gitcmd.show(rev, file), on_success(parse_lines))
    end)
  end

  function port.rev_list_count(a, b, cb)
    flow(cb, function()
      return read("rev_list_count", { a, b }, gitcmd.rev_list_count(a, b), on_success(function(stdout)
        local n = vim.trim(stdout)
        return n:find("^%d+$") and result.ok(tonumber(n)) or unexpected("rev_list_count", "not a count: " .. n)
      end))
    end)
  end

  function port.is_ancestor(a, b, cb)
    flow(cb, function()
      return read("is_ancestor", { a, b }, gitcmd.is_ancestor(a, b), function(out)
        return out.code <= 1 and result.ok(out.code == 0) or nil -- 1: not an ancestor
      end)
    end)
  end

  function port.log(range, opts, cb)
    flow(cb, function()
      local shas = type(range) == "string" and vim.split(range, "..", { plain = true }) or {}
      return read("log", shas, gitcmd.log(range, opts), on_success(parse_log))
    end)
  end

  ---Porcelain blame of one line at `rev`, or of the working tree with `with_contents` (the buffer's
  ---lines) in place of the file.
  function port.blame_line(rev, file, line, with_contents, cb)
    flow(cb, function()
      if with_contents ~= nil and not is_lines(with_contents) then
        return local_failed("blame_line", "with_contents: not a list of lines: " .. vim.inspect(with_contents))
      end
      local stdin = with_contents and (table.concat(with_contents, "\n") .. "\n")
      local built = gitcmd.blame_line(rev, file, line, with_contents ~= nil)
      return read("blame_line", { rev }, built, on_success(parse_lines), stdin)
    end)
  end

  ---No paths, no marks. git reads the attributes of a commit it lacks as unspecified, without failing,
  ---so the commit is asked for first, and a probe that fails answers its failure: no read without it.
  function port.check_attr(source, paths, cb)
    flow(cb, function()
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
        return object_missing(absent.value)
      end
      return read("check_attr", { source }, built, on_success(parse_generated))
    end)
  end

  function port.worktree_add(dir, oid, cb)
    flow(cb, function()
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
    end)
  end

  ---Removes a clean private checkout; git refuses a dirty one (worktree_failed).
  function port.worktree_remove(dir, cb)
    flow(cb, function()
      local common = common_dir("worktree_remove")
      if not common.ok then
        return common
      end
      return effect("worktree_remove", gitcmd.worktree_remove(common.value, dir), function(detail)
        return result.err({ kind = "worktree_failed", detail = detail })
      end)
    end)
  end

  ---Every worktree of the repository, its directory a real path.
  function port.worktree_list(cb)
    flow(cb, function()
      return read("worktree_list", {}, gitcmd.worktree_list(), on_success(function(stdout)
        local entries = parse_worktrees(stdout)
        if entries.ok then
          for _, e in ipairs(entries.value) do
            e.dir = real(e.dir)
          end
        end
        return entries
      end))
    end)
  end

  ---Whether the private checkout at `dir` has no change and no untracked file.
  function port.is_clean(dir, cb)
    flow(cb, function()
      local common = common_dir("is_clean")
      if not common.ok then
        return common
      end
      return read("is_clean", {}, gitcmd.status_porcelain(common.value, dir), on_success(function(stdout)
        return result.ok(stdout == "")
      end))
    end)
  end

  ---The blob id of `body`; writes no object.
  function port.hash_object(body, cb)
    flow(cb, function()
      if type(body) ~= "string" then
        return local_failed("hash_object", "not text: " .. vim.inspect(body))
      end
      return read("hash_object", {}, gitcmd.hash_object_stdin(), on_success(function(stdout)
        return sha_line("hash_object", stdout)
      end), body)
    end)
  end

  return port
end

return M
