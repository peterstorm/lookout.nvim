-- The review-tab world (CT-5; shared with CT-9 and CT-14): a repository whose bare origin carries PR
-- #142, the stand-in gh's answers for it, the checked-out and diverged layouts, and read-only views of
-- what a review tab drew. Like tests/support/world.lua it never calls setup or dispatches (AD-9, AD-15):
-- each acceptance file calls `setup`, `:Review` (nvim_cmd), keys (nvim_feedkeys) and vim.wait itself.
-- The one wait here is focus_panel's and focus_file's: they poll for the line they focus for
-- world.WAIT_MS, as a wait_for does, so a line a later read draws is found once it is drawn.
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
--
-- The stand-in gh (tests/support/gh.lua) is keyed by GraphQL operationName: the operations below are
-- the names lookout's core/gh_query.lua gives its read documents. The index and viewer names are the
-- overlay contract's (lookout.OverlayGhOperation in types/overlay.lua); the review reads follow its
-- `Lookout` prefix, with `number` the PR-detail and threads variable. Every response repeats.

local world = require("support.world")
local gh = require("support.gh")
local display = require("support.display")

local M = {}

M.SLUG = "lookout/demo"
M.URL = "https://github.com/" .. M.SLUG
M.REFS = require("support.refs").of(M.SLUG)
M.REMOTE_URL = M.URL .. ".git"
M.VIEWER = "octocat" -- the stand-in's `auth status` account
M.PR = 142
M.HEAD_REF = "feature/auth"
M.OPS = {
  index = "LookoutOpenPrs", -- open PRs, data.repository.pullRequests (types/overlay.lua)
  viewer = "LookoutViewer", -- data.viewer.login (types/overlay.lua)
  detail = "LookoutPrDetail", -- one PR, data.repository.pullRequest (tests/fixtures/graphql/review/pr_detail.json)
  threads = "LookoutReviewThreads", -- data.repository.pullRequest.reviewThreads
  commit_prs = "LookoutCommitPrs", -- data.repository.object.associatedPullRequests
}
M.NUMBER_VAR = "number"
---The GraphQL mutations lookout posts to GitHub (core/gh_mutation.lua's operation names): a call naming
---one of them is review work reaching GitHub.
M.MUTATIONS = {
  "LookoutAddPullRequestReview",
  "LookoutAddPullRequestReviewThreadReply",
  "LookoutResolveReviewThread",
  "LookoutUnresolveReviewThread",
}

-- Content (pure) -----------------------------------------------------------------------------------------

---`n` lines "local <prefix><i> = <i>", but for those `overrides` gives.
---@param prefix string
---@param n integer
---@param overrides table<integer, string>?
---@return string[]
function M.numbered(prefix, n, overrides)
  local lines = {}
  for i = 1, n do
    lines[i] = overrides and overrides[i] or ("local %s%d = %d"):format(prefix, i, i)
  end
  return lines
end

---@param lines string[]
---@return string
function M.text(lines)
  return table.concat(lines, "\n") .. "\n"
end

local numbered = M.numbered

local AUTH_BASE = numbered("v", 60, { [30] = "local secure = false", [31] = "local legacy = 1" })

local AUTH_C1 = {}
for i, line in ipairs(AUTH_BASE) do
  if i == 30 then
    AUTH_C1[#AUTH_C1 + 1] = "local secure = true"
  elseif i ~= 31 then
    AUTH_C1[#AUTH_C1 + 1] = line
  end
  if i == 45 then
    AUTH_C1[#AUTH_C1 + 1] = 'local samesite = "strict"'
  end
end

local AUTH_HEAD = vim.list_extend({ "-- session handling", "local M = {}" }, AUTH_C1)

local BASE = {
  [".gitattributes"] = { "gen/*.lua linguist-generated=true" },
  ["src/auth.lua"] = AUTH_BASE,
  ["src/user.lua"] = numbered("u", 20),
  ["src/util.lua"] = numbered("t", 10),
  ["src/old.lua"] = numbered("o", 10),
  ["gen/schema.lua"] = numbered("s", 5),
  ["package-lock.json"] = { "{", '  "lockfileVersion": 3', "}" },
}

---The PR's commits, oldest first: each a message and its files (lines, or false: deleted).
M.COMMITS = {
  { message = "Harden session cookie", files = { ["src/auth.lua"] = AUTH_C1 } },
  {
    message = "Add token module",
    files = {
      ["src/auth.lua"] = AUTH_HEAD,
      ["src/token.lua"] = numbered("k", 12),
      ["src/user.lua"] = numbered("u", 20, { [5] = 'local u5 = "five"' }),
      ["src/util.lua"] = numbered("t", 10, { [2] = "local t2 = 22" }),
      ["src/old.lua"] = false,
      ["gen/schema.lua"] = numbered("s", 5, { [1] = "local s1 = 10" }),
      ["package-lock.json"] = { "{", '  "lockfileVersion": 4', "}" },
    },
  },
}

local REVS = { base = 0, c1 = 1, head = 2 }

---A file's lines at "base" (main), "c1" or "head" (#142's head as built); nil when absent there.
---@param rev "base"|"c1"|"head"
---@param path string
---@return string[]?
function M.lines(rev, path)
  local n = assert(REVS[rev], "rev is base, c1 or head")
  local lines = BASE[path]
  for i = 1, n do
    local v = M.COMMITS[i].files[path]
    if v ~= nil then
      lines = v or nil
    end
  end
  return lines and vim.deepcopy(lines) or nil
end

---The two threads with_threads() puts on #142 (head lines of src/auth.lua).
M.THREADS = {
  {
    id = "PRRT_open",
    path = "src/auth.lua",
    line = 40,
    resolved = false,
    author = "alice",
    body = "should this be httpOnly?",
    database_id = 1001,
    url = M.URL .. "/pull/142#discussion_r1001",
  },
  {
    id = "PRRT_resolved",
    path = "src/auth.lua",
    line = 52,
    resolved = true,
    author = "bob",
    body = "use a constant here",
    database_id = 1002,
    url = M.URL .. "/pull/142#discussion_r1002",
  },
}

-- The template repository ------------------------------------------------------------------------------------

local BASE_TIME = 1765411200 -- 2025-12-11T00:00:00Z, repo.lua's commit dates start here

---File lines (or false: deleted) as the file contents repo.lua writes.
---@param files table<string, string[]|false>
---@return table<string, string|false>
function M.texts(files)
  local out = {}
  for path, lines in pairs(files) do
    out[path] = lines and M.text(lines) or false
  end
  return out
end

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
  r:commit(M.texts(BASE), "base")
  r:push("main")
  r:git({ "remote", "set-url", "origin", M.REMOTE_URL })
  r:git({ "config", ("url.%s.insteadOf"):format(r.origin), M.REMOTE_URL })
  local commits = {}
  for i, c in ipairs(M.COMMITS) do
    commits[i] = { files = M.texts(c.files), message = c.message }
  end
  local head = r:pr_head(M.PR, { commits = commits, branch = M.HEAD_REF })
  local shas = {}
  for i = 1, #M.COMMITS do
    shas[i] = vim.trim(r:origin_git({ "rev-parse", ("%s~%d"):format(head, #M.COMMITS - i) }))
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
    number = M.PR,
    title = "Refactor auth",
    body = "Moves session handling into auth.\nAdds a token module.",
    author = "alice",
    head_ref = M.HEAD_REF,
    base_ref = "main",
    head = model.commits[#model.commits],
    base = model.base,
    commits = vim.deepcopy(model.commits),
    files = vim.deepcopy(model.files),
    checks = "SUCCESS",
    state = "OPEN",
    is_draft = false,
    viewer_did_author = false,
    updated_at = BASE_TIME + 1800,
    threads = {},
  }
  return setmetatable({
    repo = r,
    root = root,
    git_dir = assert(vim.uv.fs_realpath(root .. "/.git")),
    initial = model.initial,
    prs = { [M.PR] = pr },
  }, World)
end

---@param n integer?
---@return review_world.Pr
function World:pr(n)
  return assert(self.prs[n or M.PR], "no PR " .. tostring(n))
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

---Puts M.THREADS (one open, one resolved) on a PR.
---@param n integer?
function World:with_threads(n)
  self:pr(n).threads = vim.deepcopy(M.THREADS)
end

---The options this world's specs pass to setup: the repository named for the `repos` override, then
---`extra` (keys, timeouts, ...) merged over them.
---@param extra table?
---@return table
function World:setup_opts(extra)
  return vim.tbl_deep_extend("force", { repos = { [self.root] = M.SLUG } }, extra or {})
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
    r:commit(M.texts(c.files), c.message or ("local commit %d"):format(i))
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
    commits = { { files = M.texts(files), message = message or "push" } },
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

-- The stand-in gh's answers (pure over the model) ---------------------------------------------------------

---A time as GitHub writes it: ISO-8601 UTC, whole seconds.
---@param t integer  seconds since the epoch
---@return string
function M.iso(t)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", t) --[[@as string]]
end

local iso = M.iso

local function actor(login)
  if login == nil or login == vim.NIL then
    return vim.NIL
  end
  return { login = login }
end

---A PR as GitHub's commit → PRs answer lists it (the fields LookoutCommitPrs asks for). A
---review_world.Pr is one; `merged_at` is read only for a MERGED PR, `base_ref` defaults to main.
---@class review_world.CommitPr
---@field number integer
---@field title string
---@field author string
---@field state "OPEN"|"MERGED"|"CLOSED"
---@field merged_at integer?
---@field base_ref string?

---One associatedPullRequests node, in tests/fixtures/graphql/history/commit_prs.json's shape.
---@param pr review_world.CommitPr
---@return table
function M.commit_pr_node(pr)
  local merged = pr.state == "MERGED"
  return {
    number = pr.number,
    title = pr.title,
    url = ("%s/pull/%d"):format(M.URL, pr.number),
    state = pr.state,
    merged = merged,
    mergedAt = merged and iso(assert(pr.merged_at, "a merged PR needs merged_at")) or vim.NIL,
    baseRefName = pr.base_ref or "main",
    author = { login = pr.author },
  }
end

---GitHub's LookoutCommitPrs answer for a commit associated with `nodes` (commit_pr_node values). The
---object carries __typename, as the query asks for it (core/gh_query.lua).
---@param nodes table[]
---@return table
function M.commit_prs_body(nodes)
  return { data = { repository = { object = { __typename = "Commit", associatedPullRequests = { nodes = nodes } } } } }
end

---The GraphQL variable LookoutCommitPrs names its commit in (core/gh_query.lua's commit → PRs read): the
---stand-in keys a commit's answer on it.
M.COMMIT_VAR = "oid"

---@class review_world.CommitAnswer
---@field oid string        the commit
---@field nodes table[]?    its associated PRs (commit_pr_node values)
---@field body table?       a whole answer instead (a fixture's)

---The stand-in's LookoutCommitPrs answers (World:serve's responses[OPS.commit_prs]): each listed commit's
---PRs keyed on COMMIT_VAR, then `others` (default none) for every other commit.
---@param commits review_world.CommitAnswer[]
---@param others table[]?   the PRs every other commit is associated with
---@return table[]
function M.commit_prs_answers(commits, others)
  local out = {}
  for _, c in ipairs(commits) do
    out[#out + 1] = { stdout = c.body or M.commit_prs_body(assert(c.nodes, "a commit answer needs nodes or a body")), when = { [M.COMMIT_VAR] = c.oid }, repeats = true }
  end
  out[#out + 1] = { stdout = M.commit_prs_body(others or {}), repeats = true }
  return out
end

---@class review_world.ThreadComment
---@field id integer          its databaseId (its node id is "PRRC_<id>")
---@field author string|userdata   a login, or vim.NIL for a deleted account
---@field body string
---@field created_at integer  epoch seconds
---@field url string?         default: #142's discussion_r<id>

---@class review_world.ThreadAnswer
---@field id string
---@field path string
---@field line integer        on the PR's head (RIGHT)
---@field resolved boolean
---@field comments review_world.ThreadComment[]   oldest first

---GitHub's LookoutReviewThreads answer for `threads`: one page, every thread a LINE thread on the head
---side. The one builder of that shape (World:serve answers the model's threads through it).
---@param threads review_world.ThreadAnswer[]
---@return table
function M.threads_answer(threads)
  local nodes = {}
  for i, t in ipairs(threads) do
    local comments = {}
    for k, c in ipairs(t.comments) do
      comments[k] = {
        id = "PRRC_" .. c.id,
        databaseId = c.id,
        author = actor(c.author),
        body = c.body,
        createdAt = iso(c.created_at),
        url = c.url or ("%s/pull/%d#discussion_r%d"):format(M.URL, M.PR, c.id),
      }
    end
    nodes[i] = {
      id = t.id,
      isResolved = t.resolved,
      isOutdated = false,
      subjectType = "LINE", -- GitHub always answers it; gh_parse drops a thread without one
      path = t.path,
      line = t.line,
      originalLine = t.line,
      startLine = vim.NIL,
      diffSide = "RIGHT",
      comments = { totalCount = #comments, nodes = comments },
    }
  end
  return {
    data = {
      repository = {
        pullRequest = { reviewThreads = { totalCount = #nodes, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = nodes } },
      },
    },
  }
end

---The PR's GraphQL node id (PrCore.id, addPullRequestReview's pullRequestId): distinct per PR number.
---@param pr { number: integer }
---@return string
local function node_id(pr)
  return "PR_kwDO" .. pr.number
end

---A PR's node in the index answer (LookoutOpenPrs), from the model's fields, `overrides` over it (a
---GraphQL field the model does not carry, e.g. reviewRequests). The one
---builder of that shape: World:serve answers the model's open PRs through it; a spec answering an index
---of its own builds its nodes here.
---@param pr review_world.Pr
---@param overrides table?   GraphQL fields over the node
---@return table
function M.index_node(pr, overrides)
  local files = {}
  for i, f in ipairs(pr.files) do
    files[i] = { path = f.path, additions = f.additions, deletions = f.deletions, changeType = f.change_type }
  end
  local node = {
    id = node_id(pr),
    number = pr.number,
    title = pr.title,
    url = ("%s/pull/%d"):format(M.URL, pr.number),
    isDraft = pr.is_draft,
    isCrossRepository = false,
    state = pr.state,
    author = actor(pr.author),
    viewerDidAuthor = pr.viewer_did_author,
    reviewRequests = { nodes = {} },
    headRefName = pr.head_ref,
    headRefOid = pr.head,
    baseRefName = pr.base_ref,
    baseRefOid = pr.base,
    updatedAt = iso(pr.updated_at),
    files = { totalCount = #files, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = files },
  }
  return overrides and vim.tbl_extend("force", node, overrides) or node
end

---One index page answer (LookoutOpenPrs): `nodes` (index_node values), of `opts.total` open PRs (default
---#nodes), with a next page after `opts.cursor` when `opts.has_next`.
---@param nodes table[]
---@param opts { total: integer?, has_next: boolean?, cursor: string? }?
---@return table
function M.index_page(nodes, opts)
  opts = opts or {}
  return {
    data = {
      repository = {
        pullRequests = {
          totalCount = opts.total or #nodes,
          pageInfo = { hasNextPage = opts.has_next == true, endCursor = opts.cursor or vim.NIL },
          nodes = nodes,
        },
      },
    },
  }
end

---The PR-detail answer: tests/fixtures/graphql/review/pr_detail.json with the model's values.
---@param pr review_world.Pr
---@return table
function M.detail_body(pr)
  local body = fixture("graphql/review/pr_detail.json")
  local node = body.data.repository.pullRequest
  node.id = node_id(pr)
  node.number = pr.number
  node.title = pr.title
  node.body = pr.body
  node.url = ("%s/pull/%d"):format(M.URL, pr.number)
  node.isDraft = pr.is_draft
  node.state = pr.state
  node.author = actor(pr.author)
  node.viewerDidAuthor = pr.viewer_did_author
  node.baseRefName = pr.base_ref
  node.baseRefOid = pr.base
  node.headRefName = pr.head_ref
  node.headRefOid = pr.head
  node.updatedAt = iso(pr.updated_at)
  node.commits.nodes[1].commit.oid = pr.checks_oid or pr.head
  node.commits.nodes[1].commit.statusCheckRollup = pr.checks == vim.NIL and vim.NIL or { state = pr.checks }
  node.merged = pr.state == "MERGED"
  node.closed = pr.state ~= "OPEN"
  node.mergedAt = pr.state == "MERGED" and iso(pr.merged_at or pr.updated_at) or vim.NIL
  node.mergedBy = pr.state == "MERGED" and actor(pr.merged_by) or vim.NIL
  node.closedAt = pr.state ~= "OPEN" and iso(pr.closed_at or pr.merged_at or pr.updated_at) or vim.NIL
  node.timelineItems = {
    nodes = pr.state == "CLOSED" and { { __typename = "ClosedEvent", actor = actor(pr.closed_by), createdAt = iso(pr.closed_at or pr.updated_at) } } or {},
  }
  return body
end

---@param pr review_world.Pr
local function threads_body(pr)
  return M.threads_answer(vim.tbl_map(function(t)
    return {
      id = t.id,
      path = t.path,
      line = t.line,
      resolved = t.resolved,
      comments = { { id = t.database_id, author = t.author, body = t.body, created_at = BASE_TIME + 600, url = t.url } },
    }
  end, pr.threads))
end

local function not_found(n)
  return {
    stdout = {
      data = { repository = { pullRequest = vim.NIL } },
      errors = {
        {
          type = "NOT_FOUND",
          path = { "repository", "pullRequest" },
          message = ("Could not resolve to a PullRequest with the number of %d."):format(n),
        },
      },
    },
    stderr = ("GraphQL: Could not resolve to a PullRequest with the number of %d. (repository.pullRequest)\n"):format(n),
    exit = 1,
  }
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
      open[#open + 1] = M.index_node(self.prs[n])
    end
  end
  local details = opts.details or numbers
  local missing = opts.missing or {}
  local keyed = #details + #missing > 1
  local function when(n)
    return keyed and { [M.NUMBER_VAR] = n } or nil
  end
  local detail, threads = {}, {}
  for _, n in ipairs(details) do
    local pr = self:pr(n)
    detail[#detail + 1] = { stdout = M.detail_body(pr), when = when(n), repeats = true, delay_ms = opts.detail_delay_ms }
    threads[#threads + 1] = { stdout = threads_body(pr), when = when(n), repeats = true }
  end
  for _, n in ipairs(missing) do
    detail[#detail + 1] = vim.tbl_extend("force", not_found(n), { when = when(n), repeats = true })
  end
  local responses = {
    [M.OPS.index] = {
      { stdout = M.index_page(open), repeats = true, delay_ms = opts.index_delay_ms },
    },
    [M.OPS.detail] = detail,
    [M.OPS.threads] = threads,
    [M.OPS.viewer] = { { stdout = { data = { viewer = { login = M.VIEWER } } }, repeats = true } },
    ["user"] = { { stdout = { login = M.VIEWER }, repeats = true } },
    [M.OPS.commit_prs] = { { stdout = M.commit_prs_body({}), repeats = true } },
  }
  return gh.scenario({ responses = vim.tbl_extend("force", responses, opts.responses or {}) })
end

-- What the editor shows (reads only) ---------------------------------------------------------------------

---The tab's non-floating windows, left to right (then top to bottom).
---@param tab integer?
---@return integer[]
function M.windows(tab)
  local wins = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab or vim.api.nvim_get_current_tabpage())) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      wins[#wins + 1] = w
    end
  end
  table.sort(wins, function(a, b)
    local pa, pb = vim.api.nvim_win_get_position(a), vim.api.nvim_win_get_position(b)
    if pa[2] ~= pb[2] then
      return pa[2] < pb[2]
    end
    return pa[1] < pb[1]
  end)
  return wins
end

---True for buffers lookout created through shell/safe_buf (AD-8).
---@param buf integer
---@return boolean
function M.is_safe(buf)
  return vim.api.nvim_buf_is_valid(buf) and vim.b[buf].lookout_safe == true
end

---The review tab's panel: its leftmost window, when that holds a lookout buffer.
---@param tab integer?
---@return integer? win
---@return integer? buf
function M.panel(tab)
  local win = M.windows(tab)[1]
  if win == nil then
    return nil
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if not M.is_safe(buf) then
    return nil
  end
  return win, buf
end

---The panel's lines. Raises, naming the tab, when the tab has no lookout panel: a read of a missing
---panel is never an empty panel. A poll that runs before the panel exists checks M.panel first.
---@param tab integer?
---@return string[]
function M.panel_lines(tab)
  local _, buf = M.panel(tab)
  if buf == nil then
    local page = tab or vim.api.nvim_get_current_tabpage()
    error(("no lookout panel in tab %d (tabpage %d): its leftmost window holds no lookout buffer"):format(
      vim.api.nvim_tabpage_get_number(page),
      page
    ), 2)
  end
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The file pane: the review tab's rightmost window (in split mode, the head side).
---@param tab integer?
---@return integer? win
---@return integer? buf
function M.pane(tab)
  if M.panel(tab) == nil then
    return nil
  end
  local wins = M.windows(tab)
  if #wins < 2 then
    return nil
  end
  return wins[#wins], vim.api.nvim_win_get_buf(wins[#wins])
end

---The split pair of a review tab in side-by-side mode (panel, base, head): nil in inline mode.
---@param tab integer?
---@return { base: integer, head: integer }?
function M.split(tab)
  local wins = M.windows(tab)
  if M.panel(tab) == nil or #wins ~= 3 then
    return nil
  end
  return { base = wins[2], head = wins[3] }
end

---@param buf integer
---@return string[]
function M.buf_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The buffer's name, resolved through the filesystem when it names a file.
---@param buf integer
---@return string
function M.buf_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return vim.uv.fs_realpath(name) or name
end

---The row (1-based) of the first line matching a Lua pattern, from `from`.
---@param lines string[]
---@param pattern string
---@param from integer?
---@return integer?
function M.find(lines, pattern, from)
  for i = from or 1, #lines do
    if lines[i]:find(pattern) then
      return i
    end
  end
  return nil
end

---The row of a section header ("Files", "Threads", "Pending", "Outdated", "Commits", "Description"),
---collapsed ("▸ Files …") or expanded ("Files …").
---@param lines string[]
---@param name string
---@return integer?
function M.section(lines, name)
  return M.find(lines, "^▸ " .. name .. "%f[^%w]") or M.find(lines, "^" .. name .. "%f[^%w]")
end

---Opens a working-tree file in the current window (its BufEnter runs lookout's handlers).
---@param w review_world.World
---@param rel string
---@return integer bufnr
function M.edit(w, rel)
  vim.cmd.edit(vim.fn.fnameescape(w:path(rel)))
  return vim.api.nvim_get_current_buf()
end

---The panel's section `name`: its header and the lines indented under it; {} when the panel has none.
---@param name string
---@param tab integer?
---@return string[]
function M.panel_block(name, tab)
  local lines = M.panel_lines(tab)
  local first = M.section(lines, name)
  if first == nil then
    return {}
  end
  local block = { lines[first] }
  for i = first + 1, #lines do
    if not vim.startswith(lines[i], "  ") then
      break
    end
    block[#block + 1] = lines[i]
  end
  return block
end

---The panel's "Files  n/m viewed" line, or nil.
---@return string?
function M.files_header()
  return M.panel_block("Files")[1]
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

local MARKS = { ["✓"] = "viewed", ["•"] = "changed", [" "] = "unviewed" }

---@class review_world.FileLine
---@field row integer
---@field status "viewed"|"changed"|"unviewed"
---@field change string   A, M, D, R or C
---@field path string
---@field text string

---The panel's file lines ("  <mark> <change> <path>…", mark ✓, • or a space), in order.
---@param lines string[]
---@return review_world.FileLine[]
function M.files(lines)
  local out = {}
  for row, line in ipairs(lines) do
    for mark, status in pairs(MARKS) do
      local change, path = line:match("^  " .. vim.pesc(mark) .. " ([AMDRC]) (%S+)")
      if change then
        out[#out + 1] = { row = row, status = status, change = change, path = path, text = line }
        break
      end
    end
  end
  return out
end

---The paths of the panel's file lines, in order.
---@param lines string[]
---@return string[]
function M.paths(lines)
  return vim.tbl_map(function(f)
    return f.path
  end, M.files(lines))
end

---The file line for a path, or nil.
---@param lines string[]
---@param path string
---@return review_world.FileLine?
function M.file(lines, path)
  for _, f in ipairs(M.files(lines)) do
    if f.path == path then
      return f
    end
  end
  return nil
end

---Makes a window current with the cursor on a line (what a user's motion does; no lookout code runs).
---@param win integer
---@param line integer
function M.focus(win, line)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { line, 0 })
end

---The row `row_of` finds in the current tab's panel lines, polled for world.WAIT_MS as a wait_for does:
---a line a later read draws (the threads FR-037's gx follows) is found once drawn. Nil when none is
---drawn within the wait, or the panel went away meanwhile.
---@param row_of fun(lines: string[]): integer?
---@return integer?
local function panel_row(row_of)
  local row
  vim.wait(world.WAIT_MS, function()
    row = M.panel() and row_of(M.panel_lines())
    return row ~= nil
  end, 10)
  return row
end

---Focuses the panel on its first line matching `pattern`, waiting for it to be drawn; raises when none is
---within the wait. Returns the row.
---@param pattern string
---@return integer
function M.focus_panel(pattern)
  local win = assert(M.panel(), "no review panel in the current tab")
  local row = panel_row(function(lines)
    return M.find(lines, pattern)
  end)
  if row == nil then
    error(("no panel line matches %q in:\n%s"):format(pattern, table.concat(M.panel_lines(), "\n")), 2)
  end
  M.focus(win, row)
  return row
end

---Focuses the panel on a file's line, waiting for it to be drawn; raises when the panel lists no such
---file within the wait. Returns the row.
---@param path string
---@return integer
function M.focus_file(path)
  local win = assert(M.panel(), "no review panel in the current tab")
  local row = panel_row(function(lines)
    local f = M.file(lines, path)
    return f and f.row
  end)
  if row == nil then
    error(("the panel lists no %s:\n%s"):format(path, table.concat(M.panel_lines(), "\n")), 2)
  end
  M.focus(win, row)
  return row
end

---The panel cursor's row.
---@return integer?
function M.panel_cursor()
  local win = M.panel()
  return win and vim.api.nvim_win_get_cursor(win)[1]
end

---@class review_world.Float
---@field win integer
---@field buf integer
---@field title string      the float's title as one string ("" when untitled; support.display.win_title)
---@field lines string[]    its buffer's lines
---@field safe boolean      its buffer is a lookout buffer

---The floating windows of the current tab (every tab's with `opts.all_tabs`), each with its title and
---its buffer's lines. The one float reader of the worlds: overlay_world.floats is its every-tab view.
---@param opts { all_tabs: boolean? }?
---@return review_world.Float[]
function M.floats(opts)
  local wins = (opts and opts.all_tabs) and vim.api.nvim_list_wins() or vim.api.nvim_tabpage_list_wins(0)
  local out = {}
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      local buf = vim.api.nvim_win_get_buf(w)
      out[#out + 1] = { win = w, buf = buf, title = display.win_title(w), lines = M.buf_lines(buf), safe = M.is_safe(buf) }
    end
  end
  return out
end

---The first float whose text, its title then its buffer's lines, contains `needle` (plain), or nil.
---Its `lines` are that text, the title first when the float has one: what the user reads in it (the
---blame card puts "#<n> <title>" in the title, shell/peek).
---@param needle string
---@return review_world.Float?
function M.float_with(needle)
  for _, f in ipairs(M.floats()) do
    local lines = f.title == "" and f.lines or vim.list_extend({ f.title }, f.lines)
    if table.concat(lines, "\n"):find(needle, 1, true) then
      return { win = f.win, buf = f.buf, title = f.title, lines = lines, safe = f.safe }
    end
  end
  return nil
end

---True when the current window is a float holding a lookout buffer (a composer, view or peek).
---@return boolean
function M.in_float()
  local win = vim.api.nvim_get_current_win()
  return vim.api.nvim_win_get_config(win).relative ~= "" and M.is_safe(vim.api.nvim_win_get_buf(win))
end

---Every tab's non-floating windows and their buffers: the user's layout.
---@return { tab: integer, wins: { win: integer, buf: integer }[] }[]
function M.layout()
  local out = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local wins = {}
    for _, w in ipairs(M.windows(tab)) do
      wins[#wins + 1] = { win = w, buf = vim.api.nvim_win_get_buf(w) }
    end
    out[#out + 1] = { tab = tab, wins = wins }
  end
  return out
end

---vim.fn.foldclosed(line) in a window: -1 when the line is not in a closed fold.
---@param win integer
---@param line integer
---@return integer
function M.foldclosed(win, line)
  return vim.api.nvim_win_call(win, function()
    return vim.fn.foldclosed(line)
  end)
end

---@class review_world.Mark
---@field ns string
---@field row integer   0-based
---@field col integer   0-based
---@field details vim.api.keyset.extmark_details

---Every extmark of lookout's namespaces (named "lookout…") in a buffer.
---@param buf integer
---@return review_world.Mark[]
function M.marks(buf)
  local out = {}
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:lower():find("^lookout") then
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        out[#out + 1] = { ns = name, row = m[2], col = m[3], details = m[4] }
      end
    end
  end
  table.sort(out, function(a, b)
    return a.row < b.row or (a.row == b.row and a.col < b.col)
  end)
  return out
end

---True when highlight group `group` is `target` or links to it.
---@param group any
---@param target string
---@return boolean
function M.resolves_to(group, target)
  if type(group) == "table" then
    for _, g in ipairs(group) do
      if M.resolves_to(g, target) then
        return true
      end
    end
    return false
  end
  for _ = 1, 20 do
    if type(group) ~= "string" then
      return false
    end
    if group == target then
      return true
    end
    group = vim.api.nvim_get_hl(0, { name = group, link = true }).link
  end
  return false
end

---Virtual lines lookout drew: their anchor row (0-based), side and texts.
---@param buf integer
---@return { row: integer, above: boolean, lines: string[] }[]
function M.virt_lines(buf)
  local out = {}
  for _, m in ipairs(M.marks(buf)) do
    if m.details.virt_lines then
      local lines = {}
      for i, chunks in ipairs(m.details.virt_lines) do
        local parts = {}
        for _, chunk in ipairs(chunks) do
          parts[#parts + 1] = chunk[1]
        end
        lines[i] = table.concat(parts)
      end
      out[#out + 1] = { row = m.row, above = m.details.virt_lines_above == true, lines = lines }
    end
  end
  return out
end

---True when a whole line (1-based) is highlighted with `target` (a line highlight, or a highlight from
---column 0 to the end of the line or beyond).
---@param buf integer
---@param line integer
---@param target string
---@return boolean
function M.line_highlighted(buf, line, target)
  local row = line - 1
  local len = #(vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or "")
  for _, m in ipairs(M.marks(buf)) do
    local d = m.details
    if m.row == row then
      if d.line_hl_group and M.resolves_to(d.line_hl_group, target) then
        return true
      end
      if d.hl_group and M.resolves_to(d.hl_group, target) and m.col == 0 then
        local end_row = d.end_row or row
        if d.hl_eol or end_row > row or (d.end_col or 0) >= len then
          return true
        end
      end
    end
  end
  return false
end

---The byte columns [col, end_col) highlighted with `target` on a line (1-based), merged and sorted.
---@param buf integer
---@param line integer
---@param target string
---@return { [1]: integer, [2]: integer }[]
function M.spans(buf, line, target)
  local row = line - 1
  local len = #(vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or "")
  local spans = {}
  for _, m in ipairs(M.marks(buf)) do
    local d = m.details
    if m.row == row and d.hl_group and M.resolves_to(d.hl_group, target) then
      local end_col = ((d.end_row or row) > row) and len or (d.end_col or len)
      spans[#spans + 1] = { m.col, end_col }
    end
  end
  table.sort(spans, function(a, b)
    return a[1] < b[1]
  end)
  local merged = {}
  for _, s in ipairs(spans) do
    local last = merged[#merged]
    if last and s[1] <= last[2] then
      last[2] = math.max(last[2], s[2])
    else
      merged[#merged + 1] = { s[1], s[2] }
    end
  end
  return merged
end

---The highlight extmarks of a line (1-based) whose group starts with `prefix`: { col, end_col, hl }.
---@param buf integer
---@param line integer
---@param prefix string
---@return { col: integer, end_col: integer, hl: string }[]
function M.hl_marks(buf, line, prefix)
  local out = {}
  for _, m in ipairs(M.marks(buf)) do
    local hl = m.details.hl_group
    if m.row == line - 1 and type(hl) == "string" and vim.startswith(hl, prefix) then
      out[#out + 1] = { col = m.col, end_col = m.details.end_col, hl = hl }
    end
  end
  return out
end

---A buffer-local normal-mode mapping lookout made (desc "lookout…") for `lhs`, or nil.
---@param buf integer
---@param lhs string   key notation: "<CR>", "]c", "<leader>rc"
---@return table?
function M.lookout_map(buf, lhs)
  return vim.api.nvim_buf_call(buf, function()
    local m = vim.fn.maparg(lhs, "n", false, true)
    if type(m) == "table" and m.buffer == 1 and type(m.desc) == "string" and m.desc:lower():find("^lookout") then
      return m
    end
    return nil
  end)
end

---Records every User LookoutReviewChanged event's data ({ tab, what }) from now on.
---@return { changes: { tab: integer?, what: string? }[] }
function M.record_events()
  local rec = { changes = {} }
  local group = vim.api.nvim_create_augroup("review_world_events", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutReviewChanged",
    callback = function(ev)
      rec.changes[#rec.changes + 1] = type(ev.data) == "table" and ev.data or {}
    end,
  })
  return rec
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

---What a user could see change after a key: the panel (false once the current tab has none, which is
---itself a visible change), the tab's windows (buffer, cursor), floats, tabs, and the browser and hover
---stand-ins.
---@return table
function M.observe()
  local wins = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(w)
    wins[#wins + 1] = {
      buf = vim.api.nvim_buf_get_name(buf),
      lines = vim.api.nvim_buf_line_count(buf),
      cursor = vim.api.nvim_win_get_cursor(w),
      float = vim.api.nvim_win_get_config(w).relative ~= "",
    }
  end
  return {
    panel = M.panel() ~= nil and M.panel_lines() or false,
    wins = wins,
    tabs = #vim.api.nvim_list_tabpages(),
    opened = #world.opened(),
    hovers = #world.hovers(),
  }
end

---The texts a vim.ui.select call (support.world's stand-in, world.selects()) shows for its items: each
---item's format_item text when the call gave one, else the item itself when it is a string, else its
---`text` field, else vim.inspect of it. The one reader of a select's texts (history and overlay views).
---@param sel lookout.test.Select
---@return string[]
function M.select_texts(sel)
  return vim.tbl_map(function(item)
    if sel.opts.format_item then
      return sel.opts.format_item(item)
    elseif type(item) == "string" then
      return item
    elseif type(item) == "table" and type(item.text) == "string" then
      return item.text
    end
    return vim.inspect(item)
  end, sel.items)
end

return M
