-- core/gh_parse: the GitHub trust boundary for data (AD-8 "Data parsing", AD-19, AD-26, AD-27). Pure.
-- gh's stdout enters here as text, is decoded (a JSON null field reads as an absent field; a null in a
-- list stays vim.NIL, so it is a record that fails and is dropped, never a hole that ends the list) and
-- leaves as typed values: the PR index (types/overlay.lua), PR detail with its PrState, Actor and
-- ChecksState (types/target.lua), review threads (types/comments.lua), my reviews (ReviewSummary,
-- core/submit.lua's header), the PRs of a commit (types/history.lua), the viewer and the fork parent.
-- `actor` is the one parser of a GitHub account node into an Actor, for every answer that names one, and
-- `thread_comment` the one parser of a comment, read from a thread or just posted by a reply.
-- The JSON is read by core/gh_json; a run that failed, and gh's own reports, by core/gh_run. The closed set
-- `REVIEW_STATES` is core/gh_mutation.lua's too.
--
-- Laws every parser keeps:
--   * It never raises on any stdout: every answer is a Result. A whole answer without its data is
--     fetch_failed{from = "github", op} (pr_not_found for a PR GitHub does not know).
--   * A record that fails (a PR, a file, a thread, a comment, a review, a PrRef) is dropped and
--     reported in `dropped`, never partly trusted. Reasons name fields, never bodies (AD-8 "Logging").
--   * `index` is PrIndex's only constructor: shown = #prs <= total_open, the most recently updated kept.
--   * A Thread's comments are never empty, the first is its opener: a thread whose opener fails or
--     that has no comment is dropped (CT-6). A thread whose comments.totalCount exceeds the comments
--     the answer holds is kept with those, and the unread rest is reported in `dropped`.
--   * Every login (an author, merger, closer, reviewer, the viewer, a fork's owner) is sanitized
--     (core/text) before it is held to a login's shape: one holding a control character is kept
--     cleaned, never dropped for it (FR-152); one still malformed once cleaned fails its record.

local gh_json = require("lookout.core.gh_json")
local gh_run = require("lookout.core.gh_run")
local number = require("lookout.core.number")
local path = require("lookout.core.path")
local result = require("lookout.core.result")
local text = require("lookout.core.text")
local time = require("lookout.core.time")

---A record gh_parse dropped, for the shell to log (op names and fields, never bodies).
---@class lookout.GhDropped
---@field record "pr" | "file" | "checks" | "thread" | "comment" | "review" | "pr_ref"
---@field id string?   "#<number>" or GitHub's node id, cleaned
---@field reason string

---A parsed answer and the records dropped from it.
---@class lookout.GhParsed<T>
---@field value T
---@field dropped lookout.GhDropped[]

---One page of the open-PR index (LookoutOpenPrs); `index` folds pages into a PrIndex.
---@class lookout.IndexPage
---@field total_open integer      GitHub's totalCount
---@field next_cursor string?     the `after` of the next page; nil on the last
---@field prs lookout.PrSummary[]

---One page of a PR's review threads (LookoutReviewThreads).
---@class lookout.ThreadsPage
---@field threads lookout.Thread[]
---@field unread integer        the page's threads that could not be read
---@field next_cursor string?

local M = {}

local OP = {
  index = "LookoutOpenPrs",
  detail = "LookoutPrDetail",
  threads = "LookoutReviewThreads",
  my_reviews = "LookoutMyReviews",
  commit_prs = "LookoutCommitPrs",
  viewer = "LookoutViewer",
  fork_parent = "fork_parent",
}

local decode, at, list, is_name, one_line = gh_json.decode, gh_json.at, gh_json.list, gh_json.is_name, gh_json.one_line
local is_integer, clean = number.is_integer, text.clean

-- Field parsers: each answers (accepted, value) -----------------------------------------------------------

---@alias lookout.GhField fun(v: any): boolean, any

---@type table<string, lookout.GhField>
local F = {}

function F.string(v)
  return type(v) == "string", v
end

function F.name(v)
  return is_name(v), v
end

function F.boolean(v)
  return type(v) == "boolean", v
end

function F.count(v)
  return is_integer(v) and v >= 0, v
end

function F.id(v)
  return is_integer(v) and v > 0, v
end

function F.pr_number(v)
  if type(v) ~= "number" then
    return false
  end
  local r = path.pr_number(v)
  return r.ok, r.value
end

function F.sha(v)
  local r = path.sha(v)
  return r.ok, r.value
end

function F.repo_path(v)
  local r = path.repo_path(v)
  return r.ok, r.value
end

---A file's changeType: RENAMED marks it renamed (true); any other kind, or none, leaves it unmarked (nil).
function F.renamed(v)
  if v == nil then
    return true, nil
  end
  return type(v) == "string", v == "RENAMED" or nil
end

function F.time(v)
  local t = time.parse_utc(v)
  return t ~= nil, t
end

---A login as GitHub sent it, parsed (FR-152, NFR-012): its control characters stripped and its
---whitespace collapsed (core/text), then held to a login's shape. nil when it still is not a login.
---@param v any
---@return string?
local function login_of(v)
  if type(v) ~= "string" then
    return nil
  end
  local login = clean(v)
  return login:find("^[%w][%w_.%-%[%]]*$") and login or nil
end

---The Actor a GitHub account node names: GitHub's null account (deleted, or a merger it does not name)
---is unknown; an account is a user under its login, parsed by `login_of`. nil when the node names no
---Actor, so a user without a valid login is never built.
---@param v any  the account node, nil for GitHub's null
---@return lookout.Actor?
function M.actor(v)
  if v == nil then
    return { kind = "unknown" }
  end
  local login = login_of(at(v, "login"))
  return login and { kind = "user", login = login } or nil
end

function F.actor(v)
  local actor = M.actor(v)
  return actor ~= nil, actor
end

---@param f lookout.GhField
---@return lookout.GhField
local function optional(f)
  return function(v)
    if v == nil then
      return true, nil
    end
    return f(v)
  end
end

---A record's fields: each { field, JSON key, parser }.
---@alias lookout.GhSpec { [1]: string, [2]: string, [3]: lookout.GhField }[]

---The record `spec` describes, read from `node`; nil and the first failing key's reason otherwise.
---@param node any
---@param spec lookout.GhSpec
---@return table?, string?
local function record(node, spec)
  if type(node) ~= "table" then
    return nil, "not an object"
  end
  local out = {}
  for _, f in ipairs(spec) do
    local ok, v = f[3](node[f[2]])
    if not ok then
      return nil, f[2] .. " is missing or malformed"
    end
    out[f[1]] = v
  end
  return out
end

-- Answers, dropped records and errors ------------------------------------------------------------------------

---@param dropped lookout.GhDropped[]
---@param what string  a lookout.GhDropped record kind
---@param id any       the record's number or node id as GitHub sent it
---@param reason string
local function drop(dropped, what, id, reason)
  local label = is_integer(id) and ("#" .. id) or (type(id) == "string" and one_line(id) or nil)
  dropped[#dropped + 1] = { record = what, id = label, reason = reason }
end

---The next page's cursor; false when GitHub has more but names no cursor.
---@param connection table
---@return boolean ok, string? cursor
local function next_cursor(connection)
  if at(connection, "pageInfo", "hasNextPage") ~= true then
    return true, nil
  end
  local cursor = at(connection, "pageInfo", "endCursor")
  return is_name(cursor), cursor
end

---@generic T
---@param value T
---@param dropped lookout.GhDropped[]
---@return lookout.Result
local function parsed(value, dropped)
  return result.ok({ value = value, dropped = dropped })
end

-- The open-PR index (FR-010, FR-024) ---------------------------------------------------------------------------

---@type lookout.GhSpec
local SUMMARY = {
  { "number", "number", F.pr_number },
  { "title", "title", F.string },
  { "author", "author", F.actor },
  { "is_draft", "isDraft", F.boolean },
  { "cross_repository", "isCrossRepository", F.boolean },
  { "head_ref", "headRefName", F.name },
  { "head_oid", "headRefOid", F.sha },
  { "base_ref", "baseRefName", F.name },
  { "updated_at", "updatedAt", F.time },
  { "viewer_is_author", "viewerDidAuthor", F.boolean },
}

---@type lookout.GhSpec
local FILE = {
  { "path", "path", F.repo_path },
  { "additions", "additions", F.count },
  { "deletions", "deletions", F.count },
  { "renamed", "changeType", F.renamed },
}

---FR-024: the PR requests the viewer's review when reviewRequests lists the User whose login is the
---viewer's. Logins compare case-insensitively.
---@param node table
---@param viewer string
---@return boolean
local function requests_viewer(node, viewer)
  local me = viewer:lower()
  local function is_viewer(request)
    local who = at(request, "requestedReviewer")
    local login = login_of(at(who, "login"))
    return at(who, "__typename") == "User" and login ~= nil and login:lower() == me
  end
  return vim.iter(list(at(node, "reviewRequests", "nodes"))):any(is_viewer)
end

---The PR's files GitHub listed. A dropped file, or a list GitHub cut short, marks the files truncated,
---so the overlay lists them with git after the fetch. GitHub names only a renamed file's new path, and
---marks it renamed: the HunkCache finds the old path with git's rename detection.
---@param files any
---@param number integer
---@param dropped lookout.GhDropped[]
---@return lookout.PrFile[]?, boolean
local function pr_files(files, number, dropped)
  local nodes = at(files, "nodes")
  if type(nodes) ~= "table" then
    return nil, false
  end
  local out, truncated = {}, at(files, "pageInfo", "hasNextPage") == true
  for _, node in ipairs(nodes) do
    local file, why = record(node, FILE)
    if file then
      out[#out + 1] = file
    else
      truncated = true
      drop(dropped, "file", number, "a file of the PR: " .. why)
    end
  end
  local total = at(files, "totalCount")
  return out, truncated or (is_integer(total) and total > #out)
end

---@param node any
---@param viewer string
---@param dropped lookout.GhDropped[]
---@return lookout.PrSummary?, string?
local function summary(node, viewer, dropped)
  local pr, why = record(node, SUMMARY)
  if not pr then
    return nil, why
  end
  local files, truncated = pr_files(node.files, pr.number, dropped)
  if not files then
    return nil, "files is missing or malformed"
  end
  pr.files, pr.files_truncated, pr.review_requested = files, truncated, requests_viewer(node, viewer)
  return pr
end

---One page of LookoutOpenPrs.
---@param stdout string
---@param viewer string  the viewer's login (FR-024's review_requested)
---@return lookout.Result  Result<GhParsed<IndexPage>>
function M.index_page(stdout, viewer)
  assert(type(viewer) == "string", "index_page needs the viewer's login")
  local decoded = decode(stdout)
  local connection = at(decoded, "data", "repository", "pullRequests")
  if type(at(connection, "nodes")) ~= "table" then
    return result.err(gh_run.answer_error(decoded, OP.index, "data.repository.pullRequests"))
  end
  local total = connection.totalCount
  local cursor_ok, cursor = next_cursor(connection)
  if not F.count(total) then
    return result.err(gh_run.fetch_failed(OP.index, "totalCount is missing or malformed"))
  elseif not cursor_ok then
    return result.err(gh_run.fetch_failed(OP.index, "a next page without its cursor"))
  end
  local prs, dropped = {}, {}
  for _, node in ipairs(connection.nodes) do
    local pr, why = summary(node, viewer, dropped)
    if pr then
      prs[#prs + 1] = pr
    else
      drop(dropped, "pr", at(node, "number"), why)
    end
  end
  return parsed({ total_open = total, next_cursor = cursor, prs = prs }, dropped)
end

---PrIndex's only constructor: the pages' PRs, each once at its latest update, most recently updated
---first, capped at max_prs. shown = #prs <= total_open.
---@param pages lookout.IndexPage[]
---@param max_prs integer
---@return lookout.PrIndex
function M.index(pages, max_prs)
  if not (is_integer(max_prs) and max_prs >= 1) then
    error("index needs max_prs, a positive integer (got " .. tostring(max_prs) .. ")", 2)
  end
  local latest, total = {}, 0
  for _, page in ipairs(pages) do
    total = math.max(total, page.total_open)
    for _, pr in ipairs(page.prs) do
      local seen = latest[pr.number]
      if not seen or pr.updated_at > seen.updated_at then
        latest[pr.number] = pr
      end
    end
  end
  local prs = vim.tbl_values(latest)
  table.sort(prs, function(a, b)
    if a.updated_at ~= b.updated_at then
      return a.updated_at > b.updated_at
    end
    return a.number > b.number
  end)
  local kept = vim.list_slice(prs, 1, max_prs)
  return { prs = kept, total_open = math.max(total, #prs), shown = #kept }
end

-- PR detail (AD-19, AD-27) ---------------------------------------------------------------------------------------

---@type lookout.GhSpec
local CORE = {
  { "number", "number", F.pr_number },
  { "id", "id", optional(F.name) }, -- nil only when the answer omits it (types/target.lua)
  { "title", "title", F.string },
  { "body", "body", F.string },
  { "author", "author", F.actor },
  { "url", "url", F.name },
  { "is_draft", "isDraft", F.boolean },
  { "cross_repository", "isCrossRepository", F.boolean },
  { "base_ref", "baseRefName", F.name },
  { "base_oid", "baseRefOid", F.sha },
  { "head_ref", "headRefName", F.name },
  { "head_oid", "headRefOid", F.sha },
  { "viewer_is_author", "viewerDidAuthor", F.boolean },
  { "updated_at", "updatedAt", F.time },
}

---@type table<string, lookout.ChecksState>
local ROLLUP = {
  SUCCESS = "passing",
  FAILURE = "failing",
  ERROR = "failing",
  PENDING = "pending",
  EXPECTED = "pending",
}

---AD-19: the last commit's statusCheckRollup. No rollup is none; a rollup on a commit other than the
---head is pending (the head's checks are not reported yet); an unknown state is none, with the reason.
---@param node table
---@param head lookout.Sha
---@return lookout.ChecksState, string?
local function checks(node, head)
  local commits = list(at(node, "commits", "nodes"))
  local commit = at(commits[#commits], "commit")
  local rollup = at(commit, "statusCheckRollup")
  if rollup == nil then
    return "none"
  end
  local oid = path.sha(at(commit, "oid"))
  if not (oid.ok and oid.value == head) then
    return "pending"
  end
  local state = at(rollup, "state")
  if ROLLUP[state] then
    return ROLLUP[state]
  end
  return "none", "unknown statusCheckRollup state " .. (type(state) == "string" and one_line(state) or type(state))
end

---A PR's state. A closed PR's closer and time are its last ClosedEvent's actor and createdAt; without
---one, unknown at closedAt.
---@param node table
---@return lookout.PrState?, string?
local function pr_state(node)
  local state = node.state
  if state == "OPEN" then
    return { kind = "open" }
  elseif state == "MERGED" then
    local ok, by = F.actor(node.mergedBy)
    local merged_at = time.parse_utc(node.mergedAt)
    if ok and merged_at then
      return { kind = "merged", merged_by = by, merged_at = merged_at }
    end
    return nil, "mergedBy or mergedAt is missing or malformed"
  elseif state == "CLOSED" then
    local events = list(at(node, "timelineItems", "nodes"))
    local event = events[#events]
    local ok, by = F.actor(at(event, "actor"))
    local closed_at = time.parse_utc(at(event, "createdAt")) or time.parse_utc(node.closedAt)
    if ok and closed_at then
      return { kind = "closed", closed_by = by, closed_at = closed_at }
    end
    return nil, "the ClosedEvent or closedAt is missing or malformed"
  end
  return nil, "state is missing or malformed"
end

---LookoutPrDetail for PR `number`.
---@param stdout string
---@param number integer
---@return lookout.Result  Result<GhParsed<PrDetail>>: pr_not_found{number} or fetch_failed on failure
function M.pr_detail(stdout, number)
  local decoded = decode(stdout)
  local node = at(decoded, "data", "repository", "pullRequest")
  -- a null pullRequest with no error is a PR GitHub does not know; with errors, answer_error tells
  -- NOT_FOUND from the real cause (FORBIDDEN, an SSO-protected resource, ...)
  if node == nil and type(at(decoded, "data", "repository")) == "table" and #list(at(decoded, "errors")) == 0 then
    return result.err({ kind = "pr_not_found", number = number })
  elseif type(node) ~= "table" then
    return result.err(gh_run.answer_error(decoded, OP.detail, "data.repository.pullRequest", number))
  end
  local core, why = record(node, CORE)
  local state
  if core then
    state, why = pr_state(node)
  end
  if not state then
    return result.err(gh_run.fetch_failed(OP.detail, ("PR #%d: %s"):format(number, why)))
  elseif core.number ~= number then
    return result.err(gh_run.fetch_failed(OP.detail, ("answered PR #%d for #%d"):format(core.number, number)))
  end
  local dropped = {}
  local unknown
  core.checks, unknown = checks(node, core.head_oid)
  if unknown then
    drop(dropped, "checks", number, unknown .. "; checks read none")
  end
  return parsed({ core = core, state = state }, dropped)
end

-- Review threads (FR-050, FR-051, CT-6) ---------------------------------------------------------------------------

---@type lookout.GhSpec
local THREAD = {
  { "id", "id", F.name },
  { "path", "path", F.repo_path },
  { "resolved", "isResolved", F.boolean },
}

---@type lookout.GhSpec
local COMMENT = {
  { "id", "id", F.name },
  { "database_id", "databaseId", F.id },
  { "author", "author", F.actor },
  { "body", "body", F.string },
  { "created_at", "createdAt", F.time },
  { "url", "url", F.name },
}

---The ThreadComment a GitHub comment node holds; nil and the reason when a field is missing or malformed.
---@param node any
---@return lookout.ThreadComment?, string?
function M.thread_comment(node)
  return record(node, COMMENT)
end

local SIDES = { LEFT = true, RIGHT = true }

---Where GitHub places the thread: a file-level thread; lines of one side; or outdated (GitHub's `line`
---is null), where it was written. A thread can start on the other diff side than it ends on (startDiffSide):
---its start then counts lines of the other file, so it stands on its end line alone.
---@param node table
---@return lookout.ThreadAnchor?, string?
local function anchor(node)
  local subject = node.subjectType
  if subject == "FILE" then
    return { kind = "file" }
  elseif subject ~= "LINE" then
    return nil, "subjectType is missing or malformed"
  end
  local start_side = node.startDiffSide
  if start_side ~= nil and not SIDES[start_side] then
    return nil, "startDiffSide is malformed"
  end
  local crosses = start_side ~= nil and start_side ~= node.diffSide
  ---@return lookout.Result<lookout.LineRange>
  local function lines(first, last)
    return path.line_range({ first = not crosses and first or last, last = last })
  end
  local line = node.line
  if line == nil then
    local original = lines(node.originalStartLine, node.originalLine)
    if original.ok then
      return { kind = "outdated", original = original.value }
    end
    return nil, "originalLine or originalStartLine is missing or malformed"
  end
  local range = lines(node.startLine, line)
  if range.ok and SIDES[node.diffSide] then
    return { kind = "lines", side = node.diffSide, range = range.value }
  end
  return nil, "line, startLine or diffSide is malformed"
end

---The thread's comments, oldest first, without those that could not be read. A failed opener fails the thread, so
---the first comment is always the thread's opener and the list is never empty.
---@param nodes any
---@param dropped lookout.GhDropped[]
---@return lookout.ThreadComment[]?, string?
local function comments(nodes, dropped)
  local out = {}
  for i, node in ipairs(list(nodes)) do
    local comment, why = M.thread_comment(node)
    if comment then
      out[#out + 1] = comment
    elseif i == 1 then
      return nil, "its opening comment: " .. why
    else
      drop(dropped, "comment", at(node, "id"), why)
    end
  end
  if #out == 0 then
    return nil, "no comments"
  end
  return out
end

---@param node any
---@param dropped lookout.GhDropped[]
---@return lookout.Thread?, string?
local function thread(node, dropped)
  local t, why = record(node, THREAD)
  if not t then
    return nil, why
  end
  t.anchor, why = anchor(node)
  if not t.anchor then
    return nil, why
  end
  local nodes = at(node, "comments", "nodes")
  t.comments, why = comments(nodes, dropped)
  if not t.comments then
    return nil, why
  end
  -- GitHub answers a thread's first 100 comments; the rest are reported, so a cut thread never reads as whole
  local total, read = at(node, "comments", "totalCount"), #list(nodes)
  local cut = is_integer(total) and math.max(total - read, 0) or 0
  if cut > 0 then
    drop(dropped, "comment", t.id, ("%d of the thread's %d comments were not read: the answer holds the first %d"):format(cut, total, read))
  end
  local unread = cut + read - #t.comments
  t.unread = unread > 0 and unread or nil
  return t
end

---One page of LookoutReviewThreads.
---@param stdout string
---@return lookout.Result  Result<GhParsed<ThreadsPage>>
function M.threads_page(stdout)
  local decoded = decode(stdout)
  local connection = at(decoded, "data", "repository", "pullRequest", "reviewThreads")
  if type(at(connection, "nodes")) ~= "table" then
    return result.err(gh_run.answer_error(decoded, OP.threads, "data.repository.pullRequest.reviewThreads"))
  end
  local cursor_ok, cursor = next_cursor(connection)
  if not cursor_ok then
    return result.err(gh_run.fetch_failed(OP.threads, "a next page without its cursor"))
  end
  local threads, unread, dropped = {}, 0, {}
  for _, node in ipairs(connection.nodes) do
    local t, why = thread(node, dropped)
    if t then
      threads[#threads + 1] = t
    else
      unread = unread + 1
      drop(dropped, "thread", at(node, "id"), why)
    end
  end
  return parsed({ threads = threads, unread = unread, next_cursor = cursor }, dropped)
end

-- My reviews (AD-5) ----------------------------------------------------------------------------------------------

---GitHub's PullRequestReviewState (lookout.GhReviewState): the one set every reader of a review holds its
---state to, core/gh_mutation.lua's posted_review included.
---@type table<lookout.GhReviewState, true>
M.REVIEW_STATES = { PENDING = true, COMMENTED = true, APPROVED = true, CHANGES_REQUESTED = true, DISMISSED = true }

---The comments of a review that can be read, for submit.match to compare: one that cannot be, or lies past the
---first 100, is only in the review's count.
---@param nodes any
---@return lookout.ReviewComment[]
function M.review_comments(nodes)
  local out = {}
  for _, node in ipairs(list(nodes)) do
    local path, body = at(node, "path"), at(node, "body")
    if type(path) == "string" and type(body) == "string" then
      out[#out + 1] = { path = path, body = body, edited = type(node.lastEditedAt) == "string" }
    end
  end
  return out
end

---@type lookout.GhSpec
local REVIEW = {
  { "id", "id", F.name },
  { "author", "author", F.actor },
  {
    "commit",
    "commit",
    optional(function(v)
      return F.sha(at(v, "oid"))
    end),
  },
  {
    "state",
    "state",
    function(v)
      return M.REVIEW_STATES[v] == true, v
    end,
  },
  { "body", "body", F.string },
  {
    "inline_count",
    "comments",
    function(v)
      return F.count(at(v, "totalCount"))
    end,
  },
  {
    "comments",
    "comments",
    function(v)
      return true, M.review_comments(at(v, "nodes"))
    end,
  },
  { "submitted_at", "submittedAt", optional(F.time) },
}

---LookoutMyReviews: the reviews `login` wrote on the PR (logins compare case-insensitively). A nil
---submitted_at is a review not yet submitted (PENDING). One that could not be read is dropped and, unless
---its author is someone else, listed in `unread`: it may be the review a submission asks about. GitHub
---answers the newest 100; the older ones it leaves out are reported, so a cut answer never reads as whole.
---@param stdout string
---@param login string
---@return lookout.Result  Result<GhParsed<MyReviews>>
function M.my_reviews(stdout, login)
  assert(type(login) == "string", "my_reviews needs the viewer's login")
  local decoded = decode(stdout)
  local connection = at(decoded, "data", "repository", "pullRequest", "reviews")
  local nodes = at(connection, "nodes")
  if type(nodes) ~= "table" then
    return result.err(gh_run.answer_error(decoded, OP.my_reviews, "data.repository.pullRequest.reviews"))
  end
  local me = login:lower()
  local reviews, unread, dropped = {}, {}, {}
  for _, node in ipairs(nodes) do
    local review, why = record(node, REVIEW)
    if not review then
      drop(dropped, "review", at(node, "id"), why)
      local author = at(node, "author", "login")
      if type(author) ~= "string" or author:lower() == me then
        unread[#unread + 1] = { submitted_at = time.parse_utc_lenient(at(node, "submittedAt")) }
      end
    elseif review.author.kind == "user" and review.author.login:lower() == me then
      reviews[#reviews + 1] = review
    end
  end
  local total, read = at(connection, "totalCount"), #nodes
  local number = at(decoded, "data", "repository", "pullRequest", "number")
  if is_integer(total) and total > read then
    local why = "%d of the viewer's %d reviews were not read: the answer holds the newest %d"
    drop(dropped, "review", number, why:format(total - read, total, read))
  elseif at(connection, "pageInfo", "hasPreviousPage") == true then
    drop(dropped, "review", number, ("older reviews were not read: the answer holds the newest %d"):format(read))
  end
  return parsed({ reviews = reviews, unread = unread }, dropped)
end

-- The PRs of a commit (FR-060, FR-104) ---------------------------------------------------------------------------

---@type lookout.GhSpec
local PR_REF = {
  { "number", "number", F.pr_number },
  { "title", "title", F.string },
  { "author", "author", F.actor },
  { "base_ref", "baseRefName", F.name },
}

---@param node table
---@return lookout.PrRefState?
local function pr_ref_state(node)
  if node.state == "OPEN" then
    return { kind = "open" }
  elseif node.state == "CLOSED" then
    return { kind = "closed" }
  elseif node.state == "MERGED" then
    local merged_at = time.parse_utc(node.mergedAt)
    return merged_at and { kind = "merged", at = merged_at } or nil
  end
end

---LookoutCommitPrs: the PRs GitHub associates with a commit, titles single-lined and sanitized. A commit
---GitHub does not know (object null) has none.
---@param stdout string
---@return lookout.Result  Result<GhParsed<PrRef[]>>
function M.commit_prs(stdout)
  local decoded = decode(stdout)
  local repository = at(decoded, "data", "repository")
  if type(repository) == "table" and repository.object == nil then
    return parsed({}, {})
  end
  local nodes = at(repository, "object", "associatedPullRequests", "nodes")
  if type(nodes) ~= "table" then
    return result.err(gh_run.answer_error(decoded, OP.commit_prs, "data.repository.object.associatedPullRequests"))
  end
  local prs, dropped = {}, {}
  for _, node in ipairs(nodes) do
    local pr, why = record(node, PR_REF)
    local state = pr and pr_ref_state(node)
    if state then
      pr.title, pr.state = clean(pr.title), state
      prs[#prs + 1] = pr
    else
      drop(dropped, "pr_ref", at(node, "number"), why or "state or mergedAt is missing or malformed")
    end
  end
  return parsed(prs, dropped)
end

-- The viewer and the fork parent (FR-076) ------------------------------------------------------------------------

---LookoutViewer: the viewer's login.
---@param stdout string
---@return lookout.Result  Result<string>
function M.viewer(stdout)
  local decoded = decode(stdout)
  local login = login_of(at(decoded, "data", "viewer", "login"))
  if login then
    return result.ok(login)
  end
  return result.err(gh_run.answer_error(decoded, OP.viewer, "data.viewer.login"))
end

---`gh repo view --json parent`: the repository origin was forked from, nil when origin is no fork.
---@param stdout string
---@return lookout.Result  Result<ForkParent?>
function M.fork_parent(stdout)
  local decoded = decode(stdout)
  if type(decoded) ~= "table" then
    return result.err(gh_run.fetch_failed(OP.fork_parent, "the answer is not a JSON object"))
  end
  local parent = decoded.parent
  if parent == nil then
    return result.ok(nil)
  end
  local owner, name = login_of(at(parent, "owner", "login")), at(parent, "name")
  if owner and type(name) == "string" and name:find("^[%w_.%-]+$") then
    return result.ok({ owner = owner, name = name })
  end
  return result.err(gh_run.fetch_failed(OP.fork_parent, "parent.owner.login or parent.name is missing or malformed"))
end

return M
