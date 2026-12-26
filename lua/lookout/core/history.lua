-- core/history: blame to PR and the catch-up's arithmetic (US9, US11; FR-060 to FR-062). Pure.
--   parse_blame                one line's `git blame --porcelain` -> BlameLine (nil: not porcelain)
--   parse_fugitive_blame_line  the abbreviated commit a fugitiveblame line starts with
--   choose_pr                  the PR that landed a commit on a branch
--   group                      a catch-up's first-parent log as MergedPrGroups, oldest first
--   recent_merges              the merges a first catch-up offers as start points
--   last_look_ref              refs/lookout/last-look/<branch>
--   foreign_blame              why a fugitive blame is not of the current directory's repository (nil: it is)
-- The plan's `rebased` is not here: Baseline.rebased is `not is_ancestor`, set by orchestrator/reviewed.lua
-- (types/history.lua's deviations).

local path = require("lookout.core.path")

local M = {}

---git's all-zero object id: a line no commit has yet.
---@param sha string
---@return boolean
local function is_zero(sha)
  return sha:find("^0+$") ~= nil
end

---@param porcelain lookout.BlamePorcelain
---@return lookout.BlameLine?
function M.parse_blame(porcelain)
  local commit = path.sha((porcelain[1] or ""):match("^(%x+) %d+ %d+"))
  if not commit.ok then
    return nil
  elseif is_zero(commit.value) then
    return { kind = "uncommitted" }
  end
  local headers = {}
  for i = 2, #porcelain do
    local line = porcelain[i]
    if line:sub(1, 1) == "\t" then
      break
    end
    local key, value = line:match("^(%S+) (.*)$")
    if key then
      headers[key] = value
    end
  end
  if not (headers.summary and headers.author) then
    return nil
  end
  return { kind = "commit", commit = commit.value, summary = headers.summary, git_author = headers.author }
end

---As fugitive reads it (s:BlameCommitFileLnum): an optional boundary `^`, score markers `?`/`*`, then
---the hex commit; all zeros is no commit. At least 4 hex digits (git's shortest abbreviation), then a
---space or the end.
---@param line string
---@return string?
function M.parse_fugitive_blame_line(line)
  local abbrev = line:match("^%^?[?*]*(%x+)$") or line:match("^%^?[?*]*(%x+) ")
  if not abbrev or #abbrev < 4 or #abbrev > 64 or is_zero(abbrev) then
    return nil
  end
  return abbrev:lower()
end

---Whether `a` merged before `b`, the lower number first on the same second.
---@param a lookout.PrRef  merged
---@param b lookout.PrRef  merged
---@return boolean
local function merged_earlier(a, b)
  if a.state.at ~= b.state.at then
    return a.state.at < b.state.at
  end
  return a.number < b.number
end

---The PR merged into `default_branch` among those GitHub associates with a commit: a backport of the
---same commit into another branch, an open and a closed PR never answer. The earliest merge wins.
---@param prs lookout.PrRef[]
---@param default_branch string
---@return lookout.PrRef?
function M.choose_pr(prs, default_branch)
  local chosen
  for _, pr in ipairs(prs) do
    if pr.base_ref == default_branch and pr.state.kind == "merged" and (not chosen or merged_earlier(pr, chosen)) then
      chosen = pr
    end
  end
  return chosen
end

---@param a lookout.FileEntry
---@param b lookout.FileEntry
---@return boolean
local function by_path(a, b)
  return a.path < b.path
end

---One group per commit of `commits` (newest first, as git log answers), oldest first: a PR group when
---choose_pr finds the PR that landed it on `branch`, else a direct push. Both tables hold every commit
---(`{}` for none); a missing one is a caller bug.
---@param commits lookout.LogCommit[]
---@param prs_by_commit table<lookout.Sha, lookout.PrRef[]>
---@param files_by_commit table<lookout.Sha, lookout.FileEntry[]>
---@param branch string
---@return lookout.MergedPrGroup[]
function M.group(commits, prs_by_commit, files_by_commit, branch)
  local groups = {}
  for i = #commits, 1, -1 do
    local c = commits[i]
    local prs, files = prs_by_commit[c.sha], files_by_commit[c.sha]
    assert(prs and files, "group needs the PRs and files of every commit, missing for " .. c.sha)
    files = vim.list_slice(files)
    table.sort(files, by_path)
    local pr = M.choose_pr(prs, branch)
    groups[#groups + 1] = pr and { kind = "pr", pr = pr, commit = c.sha, files = files }
      or { kind = "direct", commit = c.sha, subject = c.subject, files = files }
  end
  return groups
end

---The first `limit` merge commits of `log` (newest first), each starting a catch-up at its first parent.
---@param log lookout.LogCommit[]
---@param limit integer  >= 0
---@return lookout.RecentMerge[]
function M.recent_merges(log, limit)
  assert(type(limit) == "number" and limit >= 0 and limit % 1 == 0, "recent_merges needs a count as its limit")
  local merges = {}
  for _, c in ipairs(log) do
    if #merges == limit then
      break
    elseif #c.parents > 1 then
      merges[#merges + 1] = { merge = c.sha, from = c.parents[1], subject = c.subject, at = c.at }
    end
  end
  return merges
end

---@param branch string  a branch name, as git answers it
---@return string
function M.last_look_ref(branch)
  assert(type(branch) == "string" and branch ~= "", "last_look_ref needs a branch name")
  return "refs/lookout/last-look/" .. branch
end

---Why a commit fugitive's blame names cannot be answered from the repository whose common directory is
---`common_dir` (a real path): fugitive cannot name the git directory it blamed in, or that directory's
---real path is neither `common_dir` nor inside it (a linked worktree's). Nil: it is that repository. The
---abbreviated rev means nothing outside the repository fugitive blamed in, so neither is guessed. The
---refusal names `dir.raw`, as fugitive names it.
---@param dir lookout.BlameDir?
---@param common_dir string
---@return lookout.Error?
function M.foreign_blame(dir, common_dir)
  local detail
  if not dir then
    detail = ("fugitive cannot say which repository this blame is of; it is not answered from the current directory's repository %s"):format(common_dir)
  elseif dir.real == common_dir or vim.startswith(dir.real, common_dir .. "/") then
    return nil
  else
    detail = ("this blame is of %s, not of the current directory's repository %s"):format(dir.raw, common_dir)
  end
  return { kind = "local_failed", op = "blame", detail = detail }
end

return M
