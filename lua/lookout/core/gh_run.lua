-- core/gh_run: what a gh run says of itself, besides the data it read (AD-7, AD-13). Pure.
--   failure                     a run that exited non-zero, in the closed error set
--   rate_limit                  when the GraphQL limit resets, from `gh api rate_limit`
--   logged_in_as                the account `gh auth status` reports for a host
--   answer_error, fetch_failed  why an answer holds no data, for core/gh_parse
-- None raises on any output; every text in an error is one clean line (core/gh_json.one_line).

local gh_json = require("lookout.core.gh_json")
local number = require("lookout.core.number")
local result = require("lookout.core.result")

---A gh run that exited non-zero, as shell/process.lua answers it.
---@class lookout.GhRun
---@field code integer
---@field stdout string
---@field stderr string

---What the failed run was: its op, the host gh talked to, and the PR it read (if any).
---@class lookout.GhReadContext
---@field op string
---@field host string
---@field number integer?   a PR read: GitHub's NOT_FOUND is pr_not_found{number}

---A failed run, classified. A rate limit carries no reset time: the shell reads it next with
---`gh api rate_limit` and `rate_limit` (types/overlay.lua's GitHub boundary).
---@alias lookout.GhFailure
---| { kind: "rate_limited" }
---| { kind: "error", error: lookout.LoudError }

local M = {}

-- An answer without its data ----------------------------------------------------------------------------------

---A read GitHub did not answer, as an error.
---@param op string
---@param detail string
---@return lookout.LoudError
function M.fetch_failed(op, detail)
  return { kind = "fetch_failed", from = "github", op = op, detail = gh_json.one_line(detail) }
end

---@param errors any  GraphQL's errors list
---@param kind string
---@return boolean
local function has_error_type(errors, kind)
  for _, e in ipairs(gh_json.list(errors)) do
    if gh_json.at(e, "type") == kind then
      return true
    end
  end
  return false
end

---@param errors any
---@return string?
local function first_message(errors)
  local message = gh_json.at(errors, 1, "message")
  return gh_json.is_name(message) and message or nil
end

---Why an answer holds no `what`: GitHub's NOT_FOUND for a PR read, else its first error message.
---@param decoded any
---@param op string
---@param what string
---@param number integer?
---@return lookout.LoudError
function M.answer_error(decoded, op, what, number)
  local errors = gh_json.at(decoded, "errors")
  if number and has_error_type(errors, "NOT_FOUND") then
    return { kind = "pr_not_found", number = number }
  end
  return M.fetch_failed(op, first_message(errors) or ("the answer holds no " .. what))
end

-- gh auth status -----------------------------------------------------------------------------------------------------

---The account `gh auth status` reports for `host`: the active one when gh holds several, else the first
---named; nil when it names none it can read. gh prints `Logged in to <host> account <login>` (older: `as <login>`).
---@param output string  stdout and stderr: older gh writes the report to stderr
---@param host string
---@return string?
function M.logged_in_as(output, host)
  local lead = "Logged in to " .. vim.pesc(host)
  local login_pat = "([%w][%w_.%-%[%]]*)"
  local first, last, active
  for line in output:gmatch("[^\n]+") do
    local login = line:match(lead .. " account " .. login_pat) or line:match(lead .. " as " .. login_pat)
    if login then
      first, last = first or login, login
    elseif last and not active and line:find("Active account: true", 1, true) then
      active = last
    end
  end
  return active or first
end

-- A failed gh run (AD-7, AD-13) ------------------------------------------------------------------------------------

---`gh api rate_limit`: the GraphQL limit's reset time, as the rate_limited error it completes.
---@param stdout string
---@return lookout.Result  Result<{ kind: "rate_limited", reset_at: integer }>
function M.rate_limit(stdout)
  local reset = gh_json.at(gh_json.decode(stdout), "resources", "graphql", "reset")
  if number.is_integer(reset) and reset > 0 then
    return result.ok({ kind = "rate_limited", reset_at = reset })
  end
  return result.err(M.fetch_failed("rate_limit", "resources.graphql.reset is missing or malformed"))
end

---@param s string
---@return string?
local function first_line(s)
  for line in s:gmatch("[^\n]+") do
    local shown = gh_json.one_line(line)
    if shown ~= "" then
      return shown
    end
  end
end

---A gh run that exited non-zero, in the closed set: the primary rate limit (GitHub's RATE_LIMITED, or
---REST's "API rate limit exceeded"; a secondary limit has no reset in rate_limit, so it is a fetch
---failure); gh logged out (gh's exit 4, "gh auth login", or auth status's exit 1 "You are not logged
---into any accounts on <host>" / "... any GitHub hosts") or a rejected token (HTTP 401) is
---gh_unauthenticated{host};
---GitHub's NOT_FOUND on a PR read is pr_not_found{number}; anything else fetch_failed{from = "github"}.
---@param run lookout.GhRun
---@param ctx lookout.GhReadContext
---@return lookout.GhFailure
function M.failure(run, ctx)
  assert(type(ctx.op) == "string" and type(ctx.host) == "string", "failure needs ctx.op and ctx.host")
  local decoded = gh_json.decode(run.stdout)
  local errors = gh_json.at(decoded, "errors")
  local stderr = type(run.stderr) == "string" and run.stderr or ""
  local message = first_message(errors) or gh_json.at(decoded, "message")
  local said = (stderr .. "\n" .. (type(message) == "string" and message or "")):lower()
  if has_error_type(errors, "RATE_LIMITED") or (said:find("api rate limit", 1, true) and not said:find("secondary", 1, true)) then
    return { kind = "rate_limited" }
  elseif run.code == 4
    or said:find("gh auth login", 1, true)
    or said:find("not logged into any", 1, true)
    or said:find("bad credentials", 1, true)
    or said:find("http 401", 1, true)
  then
    return { kind = "error", error = { kind = "gh_unauthenticated", host = ctx.host } }
  elseif ctx.number and has_error_type(errors, "NOT_FOUND") then
    return { kind = "error", error = { kind = "pr_not_found", number = ctx.number } }
  end
  local detail = (type(message) == "string" and message) or first_line(stderr) or ("gh exited " .. tostring(run.code))
  return { kind = "error", error = M.fetch_failed(ctx.op, detail) }
end

return M
