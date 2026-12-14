-- Results and the closed error set (AD-7, FR-071): building them, one human line per kind, and the
-- quiet/loud split (AD-27, FR-073). Types: lua/lookout/types/errors.lua.

local text = require("lookout.core.text")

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

---Epoch seconds as `YYYY-MM-DD HH:MM:SS UTC`, computed (the core reads no clock and no time zone,
---INV-1). Days to civil date after Howard Hinnant's `civil_from_days`.
---@param epoch integer
---@return string
local function utc(epoch)
  local days = math.floor(epoch / 86400)
  local secs = epoch - days * 86400
  local z = days + 719468
  local era = math.floor(z / 146097)
  local doe = z - era * 146097 -- [0, 146096]
  local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
  local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100)) -- [0, 365], from March 1
  local mp = math.floor((5 * doy + 2) / 153) -- [0, 11], March = 0
  local day = doy - math.floor((153 * mp + 2) / 5) + 1
  local month = mp < 10 and mp + 3 or mp - 9
  local year = yoe + era * 400 + (month <= 2 and 1 or 0)
  return ("%04d-%02d-%02d %02d:%02d:%02d UTC"):format(
    year,
    month,
    day,
    math.floor(secs / 3600),
    math.floor(secs % 3600 / 60),
    secs % 60
  )
end

local REFUSED = {
  reply = "GitHub refused the reply",
  resolve = "GitHub refused to resolve the thread",
  unresolve = "GitHub refused to unresolve the thread",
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
    return "GitHub's rate limit is spent; it resets at " .. utc(e.reset_at)
  end,
  fetch_failed = function(e)
    local source = e.from == "github" and "GitHub" or "the git remote"
    return with_detail(("fetching %s from %s failed"):format(clean(e.op), source), e.detail)
  end,
  pr_not_found = function(e)
    return ("PR #%d was not found in this repository"):format(e.number)
  end,
  object_missing = function(e)
    local of_pr = e.pr and (" of PR #%d"):format(e.pr) or ""
    return ("git object %s%s is missing and could not be fetched"):format(clean(e.sha), of_pr)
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
    return e.retry_after and (line .. " and can post again after " .. utc(e.retry_after)) or line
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
  return "lookout: " .. line_of(e)(e)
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
