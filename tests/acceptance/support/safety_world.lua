-- CT-10's world (safety_spec): PR #7 of acme/widgets, a working repository behind an SSH remote, and a stand-in GitHub
-- that answers every read and mutation. It never calls setup or waits (AD-9); `new` leaves the editor in the repository.
--
--   local safety = require("acceptance.support.safety_world")
--   local w = safety.new({ [safety.OPS.submit] = safety.graphql_error("UNPROCESSABLE", "no") })
--   safety.dirty(w)   -- the state users have mid-work
--
-- The world (one template, copied per testcase):
--   * work, branch main: README.md, then "add auth" (src/auth.lua, 40 lines) and "tune auth" (a direct
--     push changing line 30), both pushed; tag v1.0. Its remote `origin` is git@github.com:acme/widgets.git
--     and the repository's core.sshCommand (ssh.variant simple) is a script beside it running the real
--     `git upload-pack` on the bare origin (CT-2's convention): remote reads, raw or with insteadOf
--     expanded, show the GitHub URL, and every fetch is served by the local origin.
--   * origin (bare): PR #7 "Harden token refresh" by alice, changing lines 10-12 of src/auth.lua, at
--     refs/pull/7/head (and refs/heads/feature/auth). The working repository lacks that commit until
--     lookout fetches it.
--   * the stand-in gh answers every read and mutation below in GitHub's GraphQL shape; `auth status`
--     and `repo view` get its defaults (logged in, no fork parent) unless a case says otherwise.

local world = require("support.world")
local gh = require("support.gh")
local github = require("acceptance.support.review_github")

local M = {}

M.PR = 7
M.FILE = "src/auth.lua"
M.SLUG = "acme/widgets"
M.HOST = "github.com"
local GITHUB_URL = ("git@%s:%s.git"):format(M.HOST, M.SLUG)
local PR_URL = ("https://%s/%s/pull/%d"):format(M.HOST, M.SLUG, M.PR)
local TITLE = "Harden token refresh"
local PR_NODE_ID = "PR_kwDOct10" -- the PR's GraphQL node id: both documents ask for `id`, GitHub always answers it
local POSTED_AT = 1765497600 -- 2025-12-12T00:00:00Z
M.THREAD_ID = "PRRT_ct10_thread"
M.THREAD_BODY = "Prefer a named constant for the refresh window."

M.OPS = {
  index = "LookoutOpenPrs",
  detail = "LookoutPrDetail",
  threads = "LookoutReviewThreads",
  viewer = "LookoutViewer",
  my_reviews = "LookoutMyReviews",
  commit_prs = "LookoutCommitPrs",
  submit = "LookoutAddPullRequestReview",
  reply = "LookoutAddPullRequestReviewThreadReply",
  resolve = "LookoutResolveReviewThread",
  unresolve = "LookoutUnresolveReviewThread",
}

local function numbered(n)
  local out = {}
  for i = 1, n do
    out[i] = ("local token_%02d = %d"):format(i, i)
  end
  return out
end

local function text_of(lines)
  return table.concat(lines, "\n") .. "\n"
end

local BASE_LINES = numbered(40)
local TUNED_LINES = vim.list_extend({}, BASE_LINES)
TUNED_LINES[30] = "local token_30 = 3000 -- tuned on main"
local PR_LINES = {}
for i, line in ipairs(TUNED_LINES) do
  PR_LINES[#PR_LINES + 1] = (i >= 10 and i <= 12) and (line .. " -- hardened by #7") or line
  if i == 12 then
    PR_LINES[#PR_LINES + 1] = "local refresh_window_s = 300"
  end
end

local function build(r)
  r:commit({ [M.FILE] = text_of(BASE_LINES) }, "add auth")
  r:push("main")
  r:commit({ [M.FILE] = text_of(TUNED_LINES) }, "tune auth")
  r:push("main")
  r:git({ "tag", "v1.0" })
  r:pr_head(M.PR, { files = { [M.FILE] = text_of(PR_LINES) }, message = TITLE, branch = "feature/auth" })
  require("acceptance.support.bench_github").serve_ssh(r, GITHUB_URL)
end

---@class ct10.World
---@field repo lookout.test.Repo
---@field head string   PR #7's head (in the origin only until lookout fetches it)
---@field base string   main
---@field since string  main's "add auth" commit: the catch-up's start point
---@field common string the git common directory

-- Stand-in GitHub answers ---------------------------------------------------------------------------------

local function index_page(w)
  local node = {
    id = PR_NODE_ID,
    number = M.PR,
    title = TITLE,
    url = PR_URL,
    author = { login = "alice" },
    isDraft = false,
    isCrossRepository = false,
    headRefName = "feature/auth",
    headRefOid = w.head,
    baseRefName = "main",
    baseRefOid = w.base,
    updatedAt = "2025-12-11T23:00:00Z",
    viewerDidAuthor = false,
    reviewRequests = { nodes = {} },
    files = {
      totalCount = 1,
      pageInfo = { hasNextPage = false, endCursor = vim.NIL },
      nodes = { { path = M.FILE, additions = 4, deletions = 3, changeType = "MODIFIED" } },
    },
  }
  return {
    data = {
      repository = {
        pullRequests = { totalCount = 1, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = { node } },
      },
    },
  }
end

---@param w ct10.World
function M.pr_detail(w)
  return {
    data = {
      repository = {
        pullRequest = {
          id = PR_NODE_ID,
          number = M.PR,
          title = TITLE,
          body = "Refresh tokens before they expire.",
          url = PR_URL,
          author = { login = "alice" },
          state = "OPEN",
          isDraft = false,
          isCrossRepository = false,
          baseRefName = "main",
          baseRefOid = w.base,
          headRefName = "feature/auth",
          headRefOid = w.head,
          viewerDidAuthor = false,
          updatedAt = "2025-12-11T23:00:00Z",
          merged = false,
          mergedAt = vim.NIL,
          mergedBy = vim.NIL,
          closed = false,
          closedAt = vim.NIL,
          commits = { nodes = { { commit = { oid = w.head, statusCheckRollup = { state = "SUCCESS" } } } } },
          timelineItems = { nodes = {} },
        },
      },
    },
  }
end

---@param w ct10.World
function M.review_threads(w)
  local comment = {
    id = "PRRC_ct10_1",
    databaseId = 1001,
    author = { login = "bob" },
    body = M.THREAD_BODY,
    createdAt = "2025-12-11T22:00:00Z",
    url = PR_URL .. "#discussion_r1001",
  }
  local thread = {
    id = M.THREAD_ID,
    isResolved = false,
    isOutdated = false,
    subjectType = "LINE",
    path = M.FILE,
    diffSide = "RIGHT",
    startDiffSide = vim.NIL,
    line = 11,
    startLine = vim.NIL,
    originalLine = 11,
    originalStartLine = vim.NIL,
    comments = { totalCount = 1, nodes = { comment } },
  }
  return {
    data = {
      repository = {
        pullRequest = {
          reviewThreads = { totalCount = 1, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = { thread } },
        },
      },
    },
  }
end

---`stdout` as a gh answer given to every call.
function M.answer(stdout)
  return { stdout = stdout, repeats = true }
end

---GitHub's error answer to a GraphQL call as gh gives it: the body on stdout, `GraphQL: <message>
---(<path>)` on stderr, exit 1.
---@param type_ string
---@param message string
---@param path string[]?
function M.graphql_error(type_, message, path)
  return {
    stdout = { data = vim.NIL, errors = { { type = type_, path = path, message = message } } },
    stderr = ("GraphQL: %s%s\n"):format(message, path and (" (" .. table.concat(path, ".") .. ")") or ""),
    exit = 1,
    repeats = true,
  }
end

---Every answer a healthy GitHub gives this world, then `overrides` per key.
---@param w ct10.World
---@param overrides table<string, table>?
---@return table<string, table>
function M.answers(w, overrides)
  local base = {
    [M.OPS.index] = M.answer(index_page(w)),
    [M.OPS.detail] = M.answer(M.pr_detail(w)),
    [M.OPS.threads] = M.answer(M.review_threads(w)),
    [M.OPS.viewer] = M.answer({ data = { viewer = { login = "carol" } } }),
    ["user"] = M.answer({ login = "carol" }),
    [M.OPS.my_reviews] = M.answer(github.no_reviews(M.PR)),
    [M.OPS.commit_prs] = M.answer(github.commit_prs_body({})),
    [M.OPS.submit] = M.answer(github.submitted_answer({ id = "PRR_ct10_1", author = "carol", body = "a review", commit = w.head, submitted_at = POSTED_AT })),
    [M.OPS.reply] = M.answer(github.reply_answer({ id = 1002, author = "carol", body = "reply", created_at = POSTED_AT, url = PR_URL .. "#discussion_r1002" })),
    [M.OPS.resolve] = M.answer({ data = { resolveReviewThread = { thread = { id = M.THREAD_ID, isResolved = true } } } }),
    [M.OPS.unresolve] = M.answer({ data = { unresolveReviewThread = { thread = { id = M.THREAD_ID, isResolved = false } } } }),
  }
  return vim.tbl_extend("force", base, overrides or {})
end

---A fresh copy of the world: the stand-in gh answering `overrides` over the healthy answers, a fresh
---shim log, and the editor's working directory in the repository.
---@param overrides table<string, table>?
---@return ct10.World
function M.new(overrides)
  local r = world.template("ct10", build)
  local w = {
    repo = r,
    head = vim.trim(r:origin_git({ "rev-parse", ("refs/pull/%d/head"):format(M.PR) })),
    base = r:rev("main"),
    since = r:rev("main~1"),
    common = vim.fs.normalize(r.dir .. "/.git"),
  }
  M.serve(w, overrides)
  world.git_log()
  vim.api.nvim_set_current_dir(r.dir)
  return w
end

---Points the stand-in at `overrides` over the healthy answers from now on (a fresh call log).
---@param w ct10.World
---@param overrides table<string, table>?
function M.serve(w, overrides)
  gh.scenario({ responses = M.answers(w, overrides) })
end

---A working repository in the state users have mid-work: an unstaged edit, a staged new file, an
---untracked file, an ignored file and a stash entry, all of which lookout must leave alone.
---@param w ct10.World
function M.dirty(w)
  local r = w.repo
  r:write({ ["README.md"] = "# stashed edit\n" })
  r:git({ "stash", "push", "-q", "-m", "ct10 keep me", "--", "README.md" })
  local edited = vim.list_extend({}, TUNED_LINES)
  edited[5] = "local token_05 = 5 -- an unsaved idea"
  r:write({ [M.FILE] = text_of(edited), ["notes.txt"] = "staged\n", ["scratch.txt"] = "untracked\n" })
  r:git({ "add", "--", "notes.txt" })
  vim.fn.mkdir(w.common .. "/info", "p")
  local fd = assert(io.open(w.common .. "/info/exclude", "ab"))
  fd:write("*.log\n")
  fd:close()
  r:write({ ["debug.log"] = "ignored\n" })
  r:snapshot()
end

return M
