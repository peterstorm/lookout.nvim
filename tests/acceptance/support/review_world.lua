-- The review-tab world (CT-5; shared with CT-9 and CT-14): a repository whose bare origin carries PR
-- #142, the stand-in gh answering for it, and the checked-out and diverged layouts. Like
-- tests/support/world.lua it never calls setup or dispatches (AD-9, AD-15): each acceptance file calls
-- `setup`, `:Review` (nvim_cmd), keys (nvim_feedkeys) and vim.wait itself. Beside it:
--   review_content   the PR's text: its files at each revision, its threads, its names
--   review_github    GitHub's answers about a PR of the model, one builder per shape
--   review_screen    what the review tab shows, read only
--
--   local rw = require("acceptance.support.review_world")
--   local w = rw.new()                 -- a fresh copy of the template repository, main checked out
--   w:serve()                          -- the stand-in gh answers for every PR in w.prs
--   w:enter()                          -- cwd = the repository, README.md in the current window
--   require("lookout").setup(w:setup_opts())
--
-- The repository. `origin` is `https://github.com/lookout/demo.git` in the repository's config, and
-- `url.<bare origin>.insteadOf` sends every fetch of that URL to the local bare origin, so lookout sees
-- a GitHub remote while git never leaves the machine. setup_opts() also names the repository through
-- the `repos` override (FR-076), so the world holds whichever way lookout reads its remotes
-- (`remote.<name>.url` as stored, or `git remote get-url`, which applies insteadOf).
--
--   main:   README.md, then "base": .gitattributes (gen/*.lua linguist-generated), src/auth.lua (60
--           lines), src/user.lua, src/util.lua, src/old.lua, gen/schema.lua, package-lock.json
--   #142 "Refactor auth" by alice, feature/auth → main, two commits built in the origin only:
--     c1 "Harden session cookie": src/auth.lua line 30 `false` → `true`, line 31 deleted,
--        `local samesite = "strict"` added after old line 45
--     c2 "Add token module": two lines on top of src/auth.lua; src/token.lua added; src/old.lua
--        deleted; one line changed in src/user.lua, src/util.lua, gen/schema.lua, package-lock.json
--   7 files: M src/auth.lua +4 −2, D src/old.lua −10, A src/token.lua +12, M src/user.lua +1 −1,
--   M src/util.lua +1 −1, and generated M gen/schema.lua, M package-lock.json (+1 −1 each).
--   src/auth.lua at the head (62 lines): 1-2 added; 3-31 = base 1-29; 32 `local secure = true`
--   (base 30 changed, base 31 deleted); 33-46 = base 32-45; 47 added; 48-62 = base 46-60. So head
--   line 40 is base (working tree) line 39.

local world = require("support.world")
local gh = require("support.gh")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")

local M = {}

M.REFS = require("support.refs").of(content.SLUG)
local REMOTE_URL = content.URL .. ".git"

-- The template repository ------------------------------------------------------------------------------------

local CHANGE_TYPES = { A = "ADDED", M = "MODIFIED", D = "DELETED" }

---A PR's files as GitHub lists them, from the origin's diff of base..head.
---@param r lookout.test.Repo
---@param base string
---@param head string
---@return { path: string, additions: integer, deletions: integer, change_type: string }[]
local function numstat(r, base, head)
  local types = {}
  for line in r:origin_git({ "diff", "--name-status", "--no-renames", base, head }):gmatch("[^\n]+") do
    local status, path = line:match("^(%a)%S*\t(.+)$")
    types[path] = assert(CHANGE_TYPES[status], line)
  end
  local files = {}
  for line in r:origin_git({ "diff", "--numstat", "--no-renames", base, head }):gmatch("[^\n]+") do
    local a, d, path = line:match("^(%S+)\t(%S+)\t(.+)$")
    files[#files + 1] = { path = path, additions = tonumber(a) or 0, deletions = tonumber(d) or 0, change_type = types[path] }
  end
  table.sort(files, function(x, y)
    return x.path < y.path
  end)
  return files
end

local built ---@type { initial: string, base: string, commits: string[], files: table[] }?

---@param r lookout.test.Repo
local function build(r)
  r:commit(content.texts(content.BASE), "base")
  r:push("main")
  r:git({ "remote", "set-url", "origin", REMOTE_URL })
  r:git({ "config", ("url.%s.insteadOf"):format(r.origin), REMOTE_URL })
  local commits = {}
  for i, c in ipairs(content.COMMITS) do
    commits[i] = { files = content.texts(c.files), message = c.message }
  end
  local head = r:pr_head(content.PR, { commits = commits, branch = content.HEAD_REF })
  local shas = {}
  for i = 1, #content.COMMITS do
    shas[i] = vim.trim(r:origin_git({ "rev-parse", ("%s~%d"):format(head, #content.COMMITS - i) }))
  end
  local base = r:rev("main")
  built = { initial = r:rev("main~1"), base = base, commits = shas, files = numstat(r, base, head) }
end

-- The world ------------------------------------------------------------------------------------------------

---One PR as the stand-in gh reports it. `checks` is the head commit's statusCheckRollup state
---(vim.NIL: no rollup); `checks_oid` the commit carrying the rollup (nil: the head).
---@class review_world.Pr
---@field number integer
---@field title string
---@field body string
---@field author string|userdata      a login, or vim.NIL (a deleted account)
---@field head_ref string
---@field base_ref string
---@field head string
---@field base string
---@field commits string[]            oldest first; the last is head
---@field files { path: string, additions: integer, deletions: integer, change_type: string }[]
---@field checks string|userdata
---@field checks_oid string?
---@field state "OPEN"|"MERGED"|"CLOSED"
---@field merged_by string|userdata?
---@field merged_at integer?
---@field closed_by string|userdata?
---@field closed_at integer?
---@field is_draft boolean
---@field viewer_did_author boolean
---@field updated_at integer
---@field threads table[]

---@class review_world.World
---@field repo lookout.test.Repo
---@field root string      the working tree (realpath)
---@field git_dir string   its common git dir (realpath)
---@field initial string   main's first commit (README.md)
---@field prs table<integer, review_world.Pr>
local World = {}
World.__index = World

---A fresh registered copy of the template (built once per run): main checked out, #142 in the origin.
---@return review_world.World
function M.new()
  local r = world.template("review", build)
  local model = assert(built)
  local root = assert(vim.uv.fs_realpath(r.dir))
  local pr = {
    number = content.PR,
    title = "Refactor auth",
    body = "Moves session handling into auth.\nAdds a token module.",
    author = "alice",
    head_ref = content.HEAD_REF,
    base_ref = "main",
    head = model.commits[#model.commits],
    base = model.base,
    commits = vim.deepcopy(model.commits),
    files = vim.deepcopy(model.files),
    checks = "SUCCESS",
    state = "OPEN",
    is_draft = false,
    viewer_did_author = false,
    updated_at = content.BASE_TIME + 1800,
    threads = {},
  }
  return setmetatable({
    repo = r,
    root = root,
    git_dir = assert(vim.uv.fs_realpath(root .. "/.git")),
    initial = model.initial,
    prs = { [content.PR] = pr },
  }, World)
end

---@param n integer?
---@return review_world.Pr
function World:pr(n)
  return assert(self.prs[n or content.PR], "no PR " .. tostring(n))
end

---An absolute path in the working tree.
---@param rel string
---@return string
function World:path(rel)
  return self.root .. "/" .. rel
end

---The 7-char abbreviation of a SHA.
---@param sha string
---@return string
function M.short(sha)
  return sha:sub(1, 7)
end

---Puts content.THREADS (one open, one resolved) on a PR.
---@param n integer?
function World:with_threads(n)
  self:pr(n).threads = vim.deepcopy(content.THREADS)
end

---The options this world's specs pass to setup: the repository named for the `repos` override, then
---`extra` (keys, timeouts, ...) merged over them.
---@param extra table?
---@return table
function World:setup_opts(extra)
  return vim.tbl_deep_extend("force", { repos = { [self.root] = content.SLUG } }, extra or {})
end

---cwd = the working tree, README.md in the current window (as a user starting Neovim there).
function World:enter()
  vim.fn.chdir(self.root)
  vim.cmd.edit(vim.fn.fnameescape(self:path("README.md")))
end

---Checks out the PR's head branch tracking origin (`at`: a commit of the PR, default its head), then
---commits `local_commits` on it. The new state is the repository's SC-002 baseline.
---@param opts { pr: integer?, at: string?, local_commits: { files: table<string, string[]|false>, message: string? }[]? }?
function World:checkout(opts)
  opts = opts or {}
  local pr = self:pr(opts.pr)
  local r = self.repo
  r:git({ "fetch", "-q", "origin", ("+refs/heads/%s:refs/remotes/origin/%s"):format(pr.head_ref, pr.head_ref) })
  r:git({ "checkout", "-q", "-b", pr.head_ref, opts.at or pr.head })
  r:git({ "branch", "-q", "--set-upstream-to=origin/" .. pr.head_ref })
  for i, c in ipairs(opts.local_commits or {}) do
    r:commit(content.texts(c.files), c.message or ("local commit %d"):format(i))
  end
end

---Pushes one commit on top of a PR's head in the origin (refs/pull/<n>/head and its branch move) and
---updates the model; call serve() again for the stand-in to report it. Returns the new head.
---@param files table<string, string[]|false>
---@param message string?
---@param n integer?
---@return string
function World:push(files, message, n)
  local pr = self:pr(n)
  local head = self.repo:pr_head(pr.number, {
    base = pr.head,
    commits = { { files = content.texts(files), message = message or "push" } },
    branch = pr.head_ref,
  })
  pr.head = head
  pr.commits[#pr.commits + 1] = head
  pr.files = numstat(self.repo, pr.base, head)
  pr.updated_at = pr.updated_at + 60
  return head
end

---Makes `git worktree add` under <common>/lookout/worktrees/ fail: a regular file stands where lookout
---creates that directory.
function World:block_worktrees()
  vim.fn.mkdir(self.git_dir .. "/lookout", "p")
  require("support.files").write(self.git_dir .. "/lookout/worktrees", "not a directory: blocks lookout's private worktrees\n")
end

---@class review_world.ServeOpts
---@field details integer[]?          PRs whose detail and threads are answered (default: every PR in w.prs)
---@field missing integer[]?          numbers answered as GitHub's NOT_FOUND
---@field detail_delay_ms integer?    delay of every PR-detail answer
---@field index_delay_ms integer?
---@field responses table?            extra responses by key, replacing the world's

---Points the stand-in gh at a fresh scenario built from the model (a fresh call log and server state).
---With more than one PR answered, detail and threads answers are matched on the `number` variable.
---@param opts review_world.ServeOpts?
---@return { path: string, log: string, state: string }
function World:serve(opts)
  opts = opts or {}
  local numbers = vim.tbl_keys(self.prs)
  table.sort(numbers)
  local open = {}
  for _, n in ipairs(numbers) do
    if self.prs[n].state == "OPEN" then
      open[#open + 1] = github.index_node(self.prs[n])
    end
  end
  local details = opts.details or numbers
  local missing = opts.missing or {}
  local keyed = #details + #missing > 1
  local function when(n)
    return keyed and { [github.NUMBER_VAR] = n } or nil
  end
  local detail, threads = {}, {}
  for _, n in ipairs(details) do
    local pr = self:pr(n)
    detail[#detail + 1] = { stdout = github.detail_body(pr), when = when(n), repeats = true, delay_ms = opts.detail_delay_ms }
    threads[#threads + 1] = { stdout = github.threads_body(pr), when = when(n), repeats = true }
  end
  for _, n in ipairs(missing) do
    detail[#detail + 1] = vim.tbl_extend("force", github.not_found(n), { when = when(n), repeats = true })
  end
  local responses = {
    [github.OPS.index] = {
      { stdout = github.index_page(open), repeats = true, delay_ms = opts.index_delay_ms },
    },
    [github.OPS.detail] = detail,
    [github.OPS.threads] = threads,
    [github.OPS.viewer] = { { stdout = { data = { viewer = { login = content.VIEWER } } }, repeats = true } },
    ["user"] = { { stdout = { login = content.VIEWER }, repeats = true } },
    [github.OPS.commit_prs] = { { stdout = github.commit_prs_body({}), repeats = true } },
  }
  return gh.scenario({ responses = vim.tbl_extend("force", responses, opts.responses or {}) })
end


-- The repository, as lookout leaves it -------------------------------------------------------------------------

---Opens a working-tree file in the current window (its BufEnter runs lookout's handlers).
---@param w review_world.World
---@param rel string
---@return integer bufnr
function M.edit(w, rel)
  vim.cmd.edit(vim.fn.fnameescape(w:path(rel)))
  return vim.api.nvim_get_current_buf()
end

---The repository's worktrees (`git worktree list --porcelain`).
---@param r lookout.test.Repo
---@return { path: string, head: string?, detached: boolean, branch: string? }[]
function M.worktrees(r)
  local out, cur = {}, nil
  for line in (r:query({ "worktree", "list", "--porcelain" }) .. "\n"):gmatch("([^\n]*)\n") do
    local path = line:match("^worktree (.+)$")
    if path then
      cur = { path = vim.uv.fs_realpath(path) or path, detached = false }
      out[#out + 1] = cur
    elseif cur and line:match("^HEAD ") then
      cur.head = line:match("^HEAD (%x+)$")
    elseif cur and line == "detached" then
      cur.detached = true
    elseif cur and line:match("^branch ") then
      cur.branch = line:match("^branch (.+)$")
    end
  end
  return out
end

---Waits until lookout has removed the worktree at `path`. The directory must be gone from the disk, and
---every process lookout started must have exited, so its `git worktree remove` has finished. Only then
---does it ask `listed()` (a read of git's worktree list) once. A list read while that removal is still
---running can fail: git deletes .git/worktrees with the last checkout, and the list stops at
---"Invalid path". Raises naming `what` if the directory outlasts `ms` (default 2 * WAIT_MS) or git still
---lists the worktree once lookout is idle.
---@param what string
---@param path string
---@param listed fun(): any   the worktree as git lists it, or nil once it is unregistered
---@param ms integer?
function M.wait_worktree_removed(what, path, listed, ms)
  ms = ms or 2 * world.WAIT_MS
  if not vim.wait(ms, function()
    return vim.fn.isdirectory(path) == 0
  end, 10) then
    error(("timed out waiting for %s: %s is still on the disk"):format(what, path), 2)
  end
  world.settle_processes(nil, ms)
  local still = listed()
  if still ~= nil then
    error(("%s: the directory is gone but git still lists it: %s"):format(what, vim.inspect(still)), 2)
  end
end

---lookout's private checkout of a PR, or nil.
---@param w review_world.World
---@return { path: string }?
function M.private_worktree(w)
  local root = w.git_dir .. "/lookout/worktrees/"
  return vim.iter(M.worktrees(w.repo)):find(function(wt)
    return vim.startswith(wt.path, root)
  end)
end

return M
