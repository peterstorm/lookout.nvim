-- Results and the closed error set (AD-7, FR-071): building them, one human line per kind, and the
-- quiet/loud split (AD-27, FR-073). Types: lua/lookout/types/errors.lua.

local text = require("lookout.core.text")
local time = require("lookout.core.time")

local M = {}

---@generic T
---@param value T
---@return lookout.Ok<T>
function M.ok(value)
  return { ok = true, value = value }
end

---@param error lookout.Error
---@return lookout.Err
function M.err(error)
  return { ok = false, error = error }
end

---The first of `results` that failed, nil when every one succeeded.
---@param results lookout.Result<any>[]
---@return lookout.Err?
function M.first_failure(results)
  for _, r in ipairs(results) do
    if not r.ok then
      return r
    end
  end
  return nil
end

---An interpolated field, made safe for a one-line notification (AD-8).
---@param s string
---@return string
local function clean(s)
  return text.single_line(text.sanitize(s))
end

---`head: detail`, or `head` alone when the detail cleans to nothing.
---@param head string
---@param detail string
---@return string
local function with_detail(head, detail)
  local d = clean(detail)
  return d == "" and head or (head .. ": " .. d)
end

local LOGIN = { missing = "git has no login for %s", refused = "%s refused git's login" }

---The command that makes gh's login git's own for `host`.
---@param host string
---@return string
function M.git_login_command(host)
  return "gh auth setup-git --hostname " .. host
end

---Why a fetch failed: git's login and how to give it one when that is the cause, else the detail.
---@param e lookout.err.FetchFailed
---@return string
function M.fetch_cause(e)
  local login = e.git_login
  if not login then
    return e.detail
  end
  return ("%s; run %s"):format(LOGIN[login.state]:format(login.host), M.git_login_command(login.host))
end

local REFUSED = {
  reply = "GitHub refused the reply",
  resolve = "GitHub refused to resolve the thread",
  unresolve = "GitHub refused to unresolve the thread",
}

---What lookout was doing with GitHub when a fetch_failed's op failed, in words: an op is lookout's own name,
---for the log. tests/shell/gh_spec.lua holds every call of the port to one of these.
---@type table<string, string>
local DOING = {
  LookoutViewer = "reading your GitHub login",
  LookoutOpenPrs = "reading the open PRs from GitHub",
  LookoutPrDetail = "reading the PR from GitHub",
  LookoutReviewThreads = "reading the PR's review threads from GitHub",
  LookoutMyReviews = "reading your reviews of the PR from GitHub",
  LookoutCommitPrs = "reading the commit's PRs from GitHub",
  LookoutAddPullRequestReview = "sending the review to GitHub",
  LookoutAddPullRequestReviewThreadReply = "sending the reply to GitHub",
  LookoutResolveReviewThread = "resolving the thread on GitHub",
  LookoutUnresolveReviewThread = "unresolving the thread on GitHub",
  auth_status = "reading gh's login",
  fork_parent = "asking GitHub whether this repository is a fork",
  rate_limit = "reading GitHub's rate limit",
}

---The closed set: one line per kind, without the `lookout: ` prefix. Its keys are the 13 kinds.
---@type table<lookout.ErrorKind, fun(e: lookout.Error): string>
local LINE = {
  not_git_repo = function(e)
    return clean(e.cwd) .. " is not inside a git repository"
  end,
  no_github_remote = function(e)
    if #e.remotes == 0 then
      return "this repository has no remotes, so no GitHub remote"
    end
    return "no remote of this repository is on GitHub (remotes: " .. table.concat(vim.tbl_map(clean, e.remotes), ", ") .. ")"
  end,
  gh_missing = function()
    return "the GitHub CLI (gh) was not found on PATH"
  end,
  gh_unauthenticated = function(e)
    local host = clean(e.host)
    return ("the GitHub CLI is not logged in to %s; run gh auth login --hostname %s"):format(host, host)
  end,
  rate_limited = function(e)
    return "GitHub's rate limit is spent; it resets at " .. time.format_utc(e.reset_at)
  end,
  fetch_failed = function(e)
    ---@cast e lookout.err.FetchFailed
    local doing = e.from == "remote" and "fetching from the git remote" or DOING[e.op] or "reading from GitHub"
    return with_detail(doing .. " failed", M.fetch_cause(e))
  end,
  pr_not_found = function(e)
    return ("PR #%d was not found in this repository"):format(e.number)
  end,
  object_missing = function(e)
    local of_pr = e.pr and (" of PR #%d"):format(e.pr) or ""
    return with_detail(("git object %s%s is missing and could not be fetched"):format(clean(e.sha), of_pr), e.cause or "")
  end,
  submit_rejected = function(e)
    local line = with_detail("GitHub rejected the review and nothing was posted", e.reason or "")
    local n = #e.per_thread
    if n == 0 then
      return line
    end
    local reasons = vim.tbl_map(function(t)
      return clean(t.reason)
    end, e.per_thread)
    return ("%s; %d comment%s refused: %s"):format(line, n, n == 1 and "" or "s", table.concat(reasons, "; "))
  end,
  submit_unknown = function(e)
    local line = ("GitHub gave no answer for the review on PR #%d, so it may have posted; submitting again checks first"):format(e.pr)
    local cause = clean(e.cause or "")
    if cause ~= "" then
      line = ("%s; the cause: %s"):format(line, cause)
    end
    return e.retry_after and (line .. " and can post again after " .. time.format_utc(e.retry_after)) or line
  end,
  worktree_failed = function(e)
    return with_detail("the private checkout failed", e.detail)
  end,
  reply_refused = function(e)
    return with_detail(assert(REFUSED[e.action], "unknown reply_refused action"), e.reason)
  end,
  local_failed = function(e)
    return with_detail(("local operation %s failed"):format(clean(e.op)), e.detail)
  end,
}

---@type table<lookout.ErrorKind, true>
local QUIET = { not_git_repo = true, no_github_remote = true, gh_missing = true }

---The error's line in the closed set; a kind outside it is a defect, raised.
---@param e lookout.Error
---@return fun(e: lookout.Error): string
local function line_of(e)
  local line = LINE[e.kind]
  if not line then
    error("error kind outside the closed set: " .. tostring(e.kind))
  end
  return line
end

---One human line for the error, prefixed `lookout: `, every interpolated field sanitized and
---single-lined, so the line holds no control character and no line break, with each field's
---whitespace collapsed to single spaces.
---@param e lookout.Error
---@return string
function M.describe(e)
  return "lookout: " .. M.reason(e)
end

---describe's line without its `lookout: ` prefix: the error as a cause, to quote inside another line.
---@param e lookout.Error
---@return string
function M.reason(e)
  return line_of(e)(e)
end

---The error, narrowed to its half of the set: quiet switches the overlay off and notifies nothing
---(FR-073), loud is shown. The only place that tells the two apart (AD-27).
---@param e lookout.Error
---@return lookout.SplitError
function M.split(e)
  line_of(e)
  if QUIET[e.kind] then
    return { kind = "quiet", error = e }
  end
  return { kind = "loud", error = e }
end

return M
