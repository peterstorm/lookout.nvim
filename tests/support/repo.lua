-- Temporary repositories for the specs: a working repository and its bare "origin" carrying
-- refs/pull/<n>/head, built with the real git (never the shim, so the shim's log holds only lookout's
-- calls), with a fixed identity and fixed commit dates (stable SHAs).
--
-- SC-002: every working repository this module builds (template copies and worktrees included) is
-- snapshotted and registered; its own mutating helpers re-snapshot; after every testcase support.world's
-- after-each cleanup, once it has ended lookout's lifetime, runs `check`: each registered repository
-- unchanged, then the list cleared. A spec that
-- changes a repository on purpose by other means (a user's edit) calls `r:snapshot()` afterwards.
-- Build repositories inside `it`: one built at file load is checked only after the file's first case.
--
--   local repo = require("support.repo")
--   local r = repo.new()                                  -- main with one commit, pushed to origin
--   r:commit({ ["a.lua"] = "x\n" }, "add a")              -- on HEAD; false deletes a file
--   local head = r:pr_head(7, { files = { ["a.lua"] = "y\n" } })  -- built in origin only
--   repo.state_snapshot(r); repo.assert_unchanged(r)

local system = require("support.system")

local M = {}

---@class lookout.test.Repo
---@field root string    the directory holding the repositories
---@field dir string     the working repository (or worktree)
---@field origin string  the bare origin
---@field registered boolean
---@field _tick integer[]  shared commit-date counter
---@field _snapshot lookout.test.Snapshot?
local Repo = {}
Repo.__index = Repo

local registered = {} ---@type lookout.test.Repo[]
---Whether the after-each check that runs `check` is installed (support.world arms it at load).
local armed = false
local SHIM = "/tests/support/bin/git"
local BASE_DATE = 1765411200 -- 2025-12-11T00:00:00Z
local IDENTITY = { name = "Lookout Test", email = "test@lookout.invalid" }

-- Process ---------------------------------------------------------------------------------------------

local function real_git()
  local g = vim.env.LOOKOUT_REAL_GIT
  if g == nil or g == "" then
    g = vim.fn.exepath("git")
  end
  if g == "" or g:sub(-#SHIM) == SHIM then
    error("support.repo needs the real git: set LOOKOUT_REAL_GIT (tests/support/world.lua does)", 3)
  end
  return g
end

local SCRUBBED = {
  GIT_DIR = true, GIT_WORK_TREE = true, GIT_INDEX_FILE = true, GIT_OBJECT_DIRECTORY = true,
  GIT_ALTERNATE_OBJECT_DIRECTORIES = true, GIT_COMMON_DIR = true, GIT_PREFIX = true, GIT_NAMESPACE = true,
}

---The real git's whole environment: Neovim's, minus the repository-selecting variables, with a
---fixed identity and no system or global config, plus `extra`.
---@param extra table<string, string>?
---@return table<string, string>
local function git_env(extra)
  local env = {}
  for k, v in pairs(vim.fn.environ()) do
    if not SCRUBBED[k] then
      env[k] = v
    end
  end
  env.GIT_CONFIG_NOSYSTEM = "1"
  env.GIT_CONFIG_GLOBAL = "/dev/null"
  env.GIT_TERMINAL_PROMPT = "0"
  env.GIT_AUTHOR_NAME, env.GIT_AUTHOR_EMAIL = IDENTITY.name, IDENTITY.email
  env.GIT_COMMITTER_NAME, env.GIT_COMMITTER_EMAIL = IDENTITY.name, IDENTITY.email
  return vim.tbl_extend("force", env, extra or {})
end

---Starts the real git (support.system: its output read whole on every Neovim); returns a waiter
---answering stdout or raising with stderr.
local function start(args, opts)
  opts = opts or {}
  local cmd = vim.list_extend({ real_git() }, args)
  local proc = system.run(cmd, { cwd = opts.cwd, stdin = opts.stdin, env = git_env(opts.env), clear_env = true })
  return function()
    local r = proc:wait()
    if r.code ~= 0 and not opts.allow_failure then
      error(("git %s failed (exit %d) in %s:\n%s"):format(table.concat(args, " "), r.code, opts.cwd or "?", r.stderr or ""), 0)
    end
    return r.stdout or "", r.code
  end
end

local function git(args, opts)
  return start(args, opts)()
end

local function trim(s)
  return (s:gsub("%s+$", ""))
end

---Creates `path` (and its parents) and answers its resolved absolute path: git writes and answers
---resolved paths, so a repository's own paths must be resolved too (macOS's temp dir is a symlink).
---@param path string
---@return string
function M.canonical_dir(path)
  vim.fn.mkdir(path, "p")
  return vim.fs.normalize(assert(vim.uv.fs_realpath(path), "cannot resolve " .. path))
end

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"), "cannot write " .. path)
  fd:write(content)
  fd:close()
end

local function sorted_paths(files)
  local paths = vim.tbl_keys(files)
  table.sort(paths)
  return paths
end

---Writes (content) or deletes (false) files under `dir`; returns the paths touched, sorted.
local function apply_files(dir, files)
  local paths = sorted_paths(files)
  for _, p in ipairs(paths) do
    if files[p] == false then
      os.remove(dir .. "/" .. p)
    else
      write_file(dir .. "/" .. p, files[p])
    end
  end
  return paths
end

-- SC-002 snapshot -------------------------------------------------------------------------------------

---@class lookout.test.Snapshot
---@field refs string[]   "<refname> <oid>" for every ref outside refs/lookout/
---@field index string    sha256 of `git ls-files --stage` (index entries: mode, blob, stage, path)
---@field stash string[]  stash entries, newest first
---@field status string   `git status --porcelain=v2 --branch` (HEAD, branch, upstream, working tree)

---The repository state lookout must never change (SC-002). The index is checksummed over its entries,
---so a stat-only refresh (racy-git) is not a change. Every read runs with --no-optional-locks.
---@param r lookout.test.Repo
---@return lookout.test.Snapshot
function M.state_snapshot(r)
  local cwd = { cwd = r.dir }
  local refs = start({ "--no-optional-locks", "for-each-ref", "--format=%(refname) %(objectname)" }, cwd)
  local index = start({ "--no-optional-locks", "ls-files", "--stage" }, cwd)
  local stash = start({ "--no-optional-locks", "stash", "list", "--format=%H %gs" }, cwd)
  local status = start({ "--no-optional-locks", "status", "--porcelain=v2", "--branch" }, cwd)
  local ref_lines = {}
  for line in refs():gmatch("[^\n]+") do
    if not vim.startswith(line, "refs/lookout/") then
      ref_lines[#ref_lines + 1] = line
    end
  end
  table.sort(ref_lines)
  local stash_lines = vim.split(trim((stash())), "\n", { trimempty = true })
  local entries = index()
  local status_text = status()
  return { refs = ref_lines, index = vim.fn.sha256(entries), stash = stash_lines, status = status_text }
end

local function list_diff(before, after)
  local b, a, out = {}, {}, {}
  for _, x in ipairs(before) do
    b[x] = true
  end
  for _, x in ipairs(after) do
    a[x] = true
  end
  for _, x in ipairs(before) do
    if not a[x] then
      out[#out + 1] = "  - " .. x
    end
  end
  for _, x in ipairs(after) do
    if not b[x] then
      out[#out + 1] = "  + " .. x
    end
  end
  return out
end

---What changed between two snapshots, one line per change (empty: unchanged).
---@param before lookout.test.Snapshot
---@param after lookout.test.Snapshot
---@return string[]
function M.snapshot_diff(before, after)
  local out = {}
  local refs = list_diff(before.refs, after.refs)
  if #refs > 0 then
    out[#out + 1] = "refs outside refs/lookout changed:"
    vim.list_extend(out, refs)
  end
  if before.index ~= after.index then
    out[#out + 1] = "index entries changed"
  end
  local stash = list_diff(before.stash, after.stash)
  if #stash > 0 then
    out[#out + 1] = "stash changed:"
    vim.list_extend(out, stash)
  end
  if before.status ~= after.status then
    out[#out + 1] = "status changed:"
    vim.list_extend(out, list_diff(vim.split(before.status, "\n", { trimempty = true }), vim.split(after.status, "\n", { trimempty = true })))
  end
  return out
end

---Raises when the repository differs from `before` (default: its registered snapshot), naming each change.
---@param r lookout.test.Repo
---@param before lookout.test.Snapshot?
function M.assert_unchanged(r, before)
  before = before or r._snapshot
  assert(before, "assert_unchanged: no snapshot for " .. r.dir)
  local diff = M.snapshot_diff(before, M.state_snapshot(r))
  if #diff > 0 then
    error(("SC-002: repository %s changed:\n%s"):format(r.dir, table.concat(diff, "\n")), 2)
  end
end

---Called by support.world once its after-each cleanup, which runs `check`, is installed. The world
---depends on this module, never the reverse: registering asks only that the world armed the check.
function M.arm()
  armed = true
end

---Snapshots and registers a repository for the after-each check. Raises unless support.world armed the
---check, so no repository is registered that nothing would check (load support.world in the spec).
---@param r lookout.test.Repo
---@return lookout.test.Repo
function M.register(r)
  if not armed then
    error("support.repo: registering a repository needs support.world loaded (its after-each cleanup runs the SC-002 check)", 2)
  end
  r.registered = true
  r._snapshot = M.state_snapshot(r)
  registered[#registered + 1] = r
  return r
end

---The after-each check: every registered repository unchanged, then the list cleared.
function M.check()
  local repos = registered
  registered = {}
  local errors = {}
  for _, r in ipairs(repos) do
    local ok, e = pcall(M.assert_unchanged, r)
    if not ok then
      errors[#errors + 1] = tostring(e)
    end
  end
  if #errors > 0 then
    error(table.concat(errors, "\n"), 0)
  end
end

---The repositories registered since the last check.
---@return lookout.test.Repo[]
function M.registered()
  return vim.list_slice(registered, 1)
end

-- Building ---------------------------------------------------------------------------------------------

local function init_bare(path)
  git({ "init", "-q", "--bare", "-b", "main", path })
  git({ "config", "uploadpack.allowAnySHA1InWant", "true" }, { cwd = path })
end

local function configure_work(dir)
  for _, kv in ipairs({
    { "user.name", IDENTITY.name },
    { "user.email", IDENTITY.email },
    { "commit.gpgsign", "false" },
    { "tag.gpgsign", "false" },
    { "core.autocrlf", "false" },
  }) do
    git({ "config", kv[1], kv[2] }, { cwd = dir })
  end
end

---@class lookout.test.RepoOpts
---@field root string?        where to build (default: a fresh temp dir)
---@field initial boolean?    false: no initial commit (default: README.md on main, pushed to origin)
---@field register boolean?   false: not snapshotted for SC-002 (templates)

---A working repository (`<root>/work`, branch main) with a bare origin (`<root>/origin.git`,
---uploadpack.allowAnySHA1InWant) as remote `origin`, its HEAD naming main as a clone's does.
---@param opts lookout.test.RepoOpts?
---@return lookout.test.Repo
function M.new(opts)
  opts = opts or {}
  local root = M.canonical_dir(opts.root or vim.fn.tempname())
  local r = setmetatable({ root = root, dir = root .. "/work", origin = root .. "/origin.git", registered = false, _tick = { 0 } }, Repo)
  init_bare(r.origin)
  git({ "init", "-q", "-b", "main", r.dir })
  configure_work(r.dir)
  git({ "remote", "add", "origin", r.origin }, { cwd = r.dir })
  if opts.initial ~= false then
    r:_commit_here({ ["README.md"] = "# lookout test repository\n" }, "initial", {})
    git({ "push", "-q", "-u", "origin", "main" }, { cwd = r.dir })
    git({ "remote", "set-head", "origin", "main" }, { cwd = r.dir }) -- as a clone has it: the default branch is no guess
  end
  if opts.register ~= false then
    M.register(r)
  end
  return r
end

---A copy of a repository tree (`cp -a`) with every absolute path into the original rewritten (remotes,
---worktree links, alternates), registered unless opts.register == false.
---@param r lookout.test.Repo
---@param dest string  a directory that does not exist yet
---@param opts { register: boolean? }?
---@return lookout.test.Repo
function M.copy(r, dest, opts)
  dest = vim.fs.normalize(dest)
  dest = M.canonical_dir(vim.fn.fnamemodify(dest, ":h")) .. "/" .. vim.fn.fnamemodify(dest, ":t")
  local res = system.run({ "cp", "-a", r.root, dest }):wait()
  if res.code ~= 0 then
    error("cp -a failed: " .. (res.stderr or ""), 2)
  end
  local from = r.root
  local pattern = from:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
  local replacement = dest:gsub("%%", "%%%%")
  for _, f in ipairs(vim.fs.find(function(name)
    return name == "config" or name == "gitdir" or name == ".git" or name == "alternates"
  end, { path = dest, limit = math.huge, type = "file" })) do
    local fd = assert(io.open(f, "rb"))
    local text = fd:read("*a")
    fd:close()
    local rewritten, n = text:gsub(pattern, replacement)
    if n > 0 then
      write_file(f, rewritten)
    end
  end
  local copy = setmetatable({
    root = dest,
    dir = dest .. r.dir:sub(#from + 1),
    origin = dest .. r.origin:sub(#from + 1),
    registered = false,
    _tick = { r._tick[1] },
  }, Repo)
  if not (opts and opts.register == false) then
    M.register(copy)
  end
  return copy
end

-- Repo methods --------------------------------------------------------------------------------------------

function Repo:_resnapshot()
  if self.registered then
    self._snapshot = M.state_snapshot(self)
  end
end

function Repo:_date(date)
  if date then
    return ("%d +0000"):format(date)
  end
  self._tick[1] = self._tick[1] + 1
  return ("%d +0000"):format(BASE_DATE + self._tick[1] * 60)
end

function Repo:_commit_here(files, message, opts)
  local paths = apply_files(self.dir, files)
  if #paths > 0 then
    git(vim.list_extend({ "add", "-A", "--" }, paths), { cwd = self.dir })
  end
  local date = self:_date(opts.date)
  git({ "commit", "-q", "--allow-empty", "-m", message }, { cwd = self.dir, env = { GIT_AUTHOR_DATE = date, GIT_COMMITTER_DATE = date } })
  return trim(git({ "rev-parse", "HEAD" }, { cwd = self.dir }))
end

---Runs the real git in the working repository and re-snapshots (it may mutate). Returns stdout.
---@param args string[]
---@param opts { stdin: string?, env: table? }?
---@return string
function Repo:git(args, opts)
  local out = git(args, vim.tbl_extend("force", opts or {}, { cwd = self.dir }))
  self:_resnapshot()
  return out
end

---Runs the real git in the working repository without re-snapshotting (reads only). Returns stdout.
---@param args string[]
---@param opts { stdin: string?, env: table?, allow_failure: boolean? }?
---@return string stdout
---@return integer code
function Repo:query(args, opts)
  return git(args, vim.tbl_extend("force", opts or {}, { cwd = self.dir }))
end

---Runs the real git in the bare origin (its refs and objects are not part of SC-002).
---@param args string[]
---@return string
function Repo:origin_git(args)
  return git(args, { cwd = self.origin })
end

---The full SHA a revision names in the working repository.
---@param rev string
---@return string
function Repo:rev(rev)
  return trim(git({ "rev-parse", "--verify", rev .. "^{commit}" }, { cwd = self.dir }))
end

---An absolute path inside the working tree.
---@param rel string
---@return string
function Repo:path(rel)
  return self.dir .. "/" .. rel
end

---Accepts the repository's current state as its SC-002 baseline.
function Repo:snapshot()
  self._snapshot = M.state_snapshot(self)
end

---Writes (content) or deletes (false) working-tree files without committing.
---@param files table<string, string|false>
function Repo:write(files)
  apply_files(self.dir, files)
  self:_resnapshot()
end

---Commits on HEAD: writes (content) or deletes (false) files, stages them, commits. Returns the SHA.
---@param files table<string, string|false>
---@param message string?
---@param opts { date: integer? }?
---@return string
function Repo:commit(files, message, opts)
  local sha = self:_commit_here(files or {}, message or "commit", opts or {})
  self:_resnapshot()
  return sha
end

---Creates a branch at `at` (default HEAD) without checking it out. Returns its SHA.
---@param name string
---@param at string?
---@return string
function Repo:branch(name, at)
  git({ "branch", name, at or "HEAD" }, { cwd = self.dir })
  self:_resnapshot()
  return self:rev(name)
end

---Checks out a branch or revision (`create`: a new branch at HEAD).
---@param name string
---@param opts { create: boolean? }?
function Repo:checkout(name, opts)
  git(opts and opts.create and { "checkout", "-q", "-b", name } or { "checkout", "-q", name }, { cwd = self.dir })
  self:_resnapshot()
end

---Pushes a refspec to a remote (default origin); `+` forces.
---@param refspec string
---@param remote string?
function Repo:push(refspec, remote)
  git({ "push", "-q", remote or "origin", refspec }, { cwd = self.dir })
  self:_resnapshot()
end

---A commit on `parent` built with plumbing in one repository (default: the origin), touching neither
---HEAD, the index nor the working tree. `files` maps paths to content or false (delete).
---@param parent string?  a revision in that repository (nil: a root commit)
---@param files table<string, string|false>
---@param message string?
---@param opts { where: "origin"|"work"|string?, date: integer? }?
---@return string sha
function Repo:commit_on(parent, files, message, opts)
  opts = opts or {}
  local where = (opts.where == nil or opts.where == "origin") and self.origin or opts.where == "work" and self.dir or opts.where
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p")
  local env = { GIT_INDEX_FILE = tmp .. "/index" }
  if parent then
    git({ "read-tree", parent }, { cwd = where, env = env })
  end
  local adds, info = {}, {}
  for _, p in ipairs(sorted_paths(files)) do
    if files[p] == false then
      info[#info + 1] = ("0 %s\t%s"):format(("0"):rep(40), p)
    else
      local f = ("%s/blob%d"):format(tmp, #adds + 1)
      write_file(f, files[p])
      adds[#adds + 1] = { path = p, file = f }
    end
  end
  if #adds > 0 then
    local oids = vim.split(trim(git(vim.list_extend({ "hash-object", "-w", "--" }, vim.tbl_map(function(a)
      return a.file
    end, adds)), { cwd = where })), "\n")
    for i, a in ipairs(adds) do
      info[#info + 1] = ("100644 %s\t%s"):format(oids[i], a.path)
    end
  end
  if #info > 0 then
    git({ "update-index", "--index-info" }, { cwd = where, env = env, stdin = table.concat(info, "\n") .. "\n" })
  end
  local tree = trim(git({ "write-tree" }, { cwd = where, env = env }))
  local date = self:_date(opts.date)
  local args = { "commit-tree", tree, "-m", message or "commit" }
  if parent then
    vim.list_extend(args, { "-p", parent })
  end
  local sha = trim(git(args, { cwd = where, env = { GIT_AUTHOR_DATE = date, GIT_COMMITTER_DATE = date } }))
  vim.fn.delete(tmp, "rf")
  return sha
end

---@class lookout.test.PrHeadOpts
---@field base string?        the revision the PR starts from, in the origin (default "main")
---@field files table<string, string|false>?  one commit's changes (or `commits`)
---@field message string?
---@field commits { files: table<string, string|false>, message: string? }[]?
---@field branch string?      also set refs/heads/<branch> in the origin (the PR's head branch)
---@field remote string?      a remote added with add_remote (default: origin)

---Builds a PR's head commit(s) in the origin only (the working repository lacks the objects until it
---fetches them) and points `refs/pull/<n>/head` at the last; a second call moves the head (a force push).
---@param n integer
---@param opts lookout.test.PrHeadOpts
---@return string head_sha
function Repo:pr_head(n, opts)
  assert(type(n) == "number" and n >= 1 and n == math.floor(n), "pr_head: n must be a positive integer")
  local where = opts.remote and self.root .. "/" .. opts.remote .. ".git" or self.origin
  local commits = opts.commits or { { files = opts.files or {}, message = opts.message } }
  local parent = trim(git({ "rev-parse", "--verify", (opts.base or "main") .. "^{commit}" }, { cwd = where }))
  for i, c in ipairs(commits) do
    parent = self:commit_on(parent, c.files or {}, c.message or ("PR #%d commit %d"):format(n, i), { where = where })
  end
  git({ "update-ref", ("refs/pull/%d/head"):format(n), parent }, { cwd = where })
  if opts.branch then
    git({ "update-ref", "refs/heads/" .. opts.branch, parent }, { cwd = where })
  end
  return parent
end

---Adds another bare remote (`<root>/<name>.git`, a fork's upstream) to the working repository.
---@param name string
---@return string path
function Repo:add_remote(name)
  local path = self.root .. "/" .. name .. ".git"
  init_bare(path)
  git({ "remote", "add", name, path }, { cwd = self.dir })
  self:_resnapshot()
  return path
end

---A linked worktree of the working repository at `<root>/<name>` (detached at `rev`, default HEAD),
---as a registered repository sharing this one's origin.
---@param name string
---@param rev string?
---@return lookout.test.Repo
function Repo:add_worktree(name, rev)
  local path = self.root .. "/" .. name
  git({ "worktree", "add", "-q", "--detach", path, rev or "HEAD" }, { cwd = self.dir })
  self:_resnapshot()
  local wt = setmetatable({ root = self.root, dir = path, origin = self.origin, registered = false, _tick = self._tick }, Repo)
  if self.registered then
    M.register(wt)
  end
  return wt
end

return M
