-- core/gh_query: the GraphQL read documents, and the one owner of the GraphQL call encoding (AD-8;
-- OWN-2). Pure.
--
-- Every GraphQL call is `gh api graphql --hostname <host> --input -` with one JSON body
-- { query, variables, operationName } (vim.json.encode) on the process's stdin. No value goes through
-- gh's -F (which coerces `true`, `123`, `null` and reads `@file`) or -f, and nothing is spliced into a
-- query: a document is a constant and every input travels in `variables`, where any string decodes
-- byte-equal. `graphql` is the only builder of that call; core/gh_mutation.lua reuses it for its
-- mutations, and tests/core/gh_query_spec.lua fails if a second lookout file holds the argv literal.
--
-- The operation names and variables are the contract the stand-in gh keys on (types/overlay.lua,
-- types/target.lua, types/comments.lua). Inputs are typed values (lookout.GitHubRepo, PrNumber, Sha);
-- one that is not is the caller's defect and raises.

local path = require("lookout.core.path")

local M = {}

---One gh process: its argv, and the body it reads on stdin.
---@class lookout.GhRequest
---@field argv string[]
---@field stdin string

---Open PRs per index page; the Session asks for pages until it holds `max_prs` (two at the default).
M.INDEX_PAGE_SIZE = 100

-- The encoding (OWN-2) ---------------------------------------------------------------------------------

---The host as an argv element: it cannot read as an option, and holds no space or control character.
---@param host any
---@return string
local function host_arg(host)
  if type(host) ~= "string" or not host:find("^%w[^%s%c]*$") then
    error("gh_query: not a GitHub host: " .. vim.inspect(host), 3)
  end
  return host
end

---The GraphQL call running `document` on `host` with `variables`. The operationName is the document's
---own name, so the two cannot disagree; a document without one raises.
---@param host string                 "github.com" or a GitHub Enterprise host
---@param document string             a constant `query|mutation <Name>(...) { ... }` document
---@param variables table<string, string|integer|boolean>
---@return lookout.GhRequest
function M.graphql(host, document, variables)
  local name = document:match("^%s*query%s+([%a_][%w_]*)") or document:match("^%s*mutation%s+([%a_][%w_]*)")
  if not name then
    error("gh_query: a document without an operation name: " .. document, 2)
  end
  return {
    argv = { "api", "graphql", "--hostname", host_arg(host), "--input", "-" },
    stdin = vim.json.encode({
      query = document,
      variables = next(variables) == nil and vim.empty_dict() or variables,
      operationName = name,
    }),
  }
end

-- Typed inputs -----------------------------------------------------------------------------------------

---@param what string
---@param v any
---@return string
local function text(what, v)
  if type(v) ~= "string" then
    error(("gh_query: the %s is not a string: %s"):format(what, vim.inspect(v)), 4)
  end
  return v
end

---@param n any
---@return lookout.PrNumber
local function pr_number(n)
  local r = type(n) == "number" and path.pr_number(n) or nil
  if not (r and r.ok) then
    error("gh_query: not a PR number: " .. vim.inspect(n), 3)
  end
  return r.value
end

---@param v any
---@return lookout.Sha
local function sha(v)
  local r = path.sha(v)
  if not r.ok then
    error("gh_query: not a sha: " .. vim.inspect(v), 3)
  end
  return r.value
end

---The repository-scoped GraphQL call on `repo.host`: `owner` and `name` join the document's own
---variables in a new table (the repository's win over a same-named key), so `variables` is left as the
---caller passed it (FR-076).
---@param repo lookout.GitHubRepo
---@param document string
---@param variables table<string, string|integer>
---@return lookout.GhRequest
function M.on_repo(repo, document, variables)
  local scoped = { owner = text("owner", repo.owner), name = text("name", repo.name) }
  return M.graphql(repo.host, document, vim.tbl_extend("force", variables, scoped))
end

---@param after any
---@return string?
local function cursor(after)
  return after ~= nil and text("cursor", after) or nil
end

-- The read documents -----------------------------------------------------------------------------------

local OPEN_PRS = ([[
query LookoutOpenPrs($owner: String!, $name: String!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, first: %d, after: $after, orderBy: { field: UPDATED_AT, direction: DESC }) {
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        id number title url isDraft isCrossRepository
        author { login }
        headRefName headRefOid baseRefName baseRefOid
        updatedAt viewerDidAuthor
        reviewRequests(first: 100) { nodes { requestedReviewer { __typename ... on User { login } } } }
        files(first: 100) {
          totalCount
          pageInfo { hasNextPage endCursor }
          nodes { path additions deletions changeType }
        }
      }
    }
  }
}]]):format(M.INDEX_PAGE_SIZE)

local PR_DETAIL = [[
query LookoutPrDetail($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id number title body url isDraft isCrossRepository
      author { login }
      viewerDidAuthor
      baseRefName baseRefOid headRefName headRefOid
      updatedAt
      state merged mergedAt mergedBy { login } closed closedAt
      commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
      timelineItems(last: 1, itemTypes: [CLOSED_EVENT]) {
        nodes { __typename ... on ClosedEvent { actor { login } createdAt } }
      }
    }
  }
}]]

local THREADS = [[
query LookoutReviewThreads($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $after) {
        totalCount
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved isOutdated subjectType
          path diffSide startDiffSide line startLine originalLine originalStartLine
          comments(first: 100) {
            totalCount
            nodes { id databaseId author { login } body createdAt url }
          }
        }
      }
    }
  }
}]]

local MY_REVIEWS = [[
query LookoutMyReviews($owner: String!, $name: String!, $number: Int!, $login: String!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      number
      reviews(last: 100, author: $login) {
        totalCount
        pageInfo { hasPreviousPage startCursor }
        nodes {
          id author { login } state body submittedAt
          commit { oid }
          comments(first: 100) {
            totalCount
            nodes { path body lastEditedAt }
          }
        }
      }
    }
  }
}]]

local COMMIT_PRS = [[
query LookoutCommitPrs($owner: String!, $name: String!, $oid: GitObjectID!) {
  repository(owner: $owner, name: $name) {
    object(oid: $oid) {
      __typename
      ... on Commit {
        associatedPullRequests(first: 100) {
          nodes { number title url state merged mergedAt baseRefName author { login } }
        }
      }
    }
  }
}]]

local VIEWER = [[
query LookoutViewer {
  viewer { login }
}]]

---One page of the open-PR index, newest update first: the first without `after`, the next after the
---previous page's endCursor.
---@param repo lookout.GitHubRepo
---@param after string?
---@return lookout.GhRequest
function M.open_prs(repo, after)
  return M.on_repo(repo, OPEN_PRS, { after = cursor(after) })
end

---One PR: every PrCore field (its node id, addPullRequestReview's pullRequestId, among them), the head
---commit's check rollup with its oid, and the state (mergedBy, mergedAt, the last ClosedEvent's actor and
---time).
---@param repo lookout.GitHubRepo
---@param number lookout.PrNumber
---@return lookout.GhRequest
function M.pr_detail(repo, number)
  return M.on_repo(repo, PR_DETAIL, { number = pr_number(number) })
end

---One page of a PR's review threads with their comments.
---@param repo lookout.GitHubRepo
---@param number lookout.PrNumber
---@param after string?
---@return lookout.GhRequest
function M.threads(repo, number, after)
  return M.on_repo(repo, THREADS, { number = pr_number(number), after = cursor(after) })
end

---The latest reviews `login` wrote on a PR (LC-1's reconcile query).
---@param repo lookout.GitHubRepo
---@param number lookout.PrNumber
---@param login string
---@return lookout.GhRequest
function M.my_reviews(repo, number, login)
  return M.on_repo(repo, MY_REVIEWS, { number = pr_number(number), login = text("login", login) })
end

---The PRs a commit belongs to (blame to PR).
---@param repo lookout.GitHubRepo
---@param oid lookout.Sha
---@return lookout.GhRequest
function M.commit_prs(repo, oid)
  return M.on_repo(repo, COMMIT_PRS, { oid = sha(oid) })
end

---The viewer's login on `host`.
---@param host string
---@return lookout.GhRequest
function M.viewer(host)
  return M.graphql(host, VIEWER, {})
end

return M
