-- core/urls: the only builder of browser links (AD-8). Pure. Every URL is assembled from parsed parts:
-- the session's GitHubRepo (github.com or a GitHub Enterprise host), a PR number, a Sha, a RepoPath, branch
-- names. A thread URL that GitHub returned is accepted only as https://<session host>/<owner>/<name>/pull/<n>#<id>
-- and is rebuilt from those parts, never passed through.

local M = {}

---Percent-encodes every byte but RFC 3986 unreserved characters and "/", so path segments and ref
---names keep their slashes and no '#', '?', '%', space or non-ASCII byte changes the URL's meaning.
---@param s string
---@return string
local function escape(s)
  return (s:gsub("[^A-Za-z0-9%-._~/]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

---@param repo { host: string, owner: string, name: string }
---@return string
local function root(repo)
  return ("https://%s/%s/%s"):format(repo.host, repo.owner, repo.name)
end

---@param repo lookout.GitHubRepo
---@param n integer
---@return string
function M.pr(repo, n)
  return ("%s/pull/%d"):format(root(repo), n)
end

---@param repo lookout.GitHubRepo
---@param sha lookout.Sha
---@return string
function M.commit(repo, sha)
  return ("%s/commit/%s"):format(root(repo), sha)
end

---The file at a commit, at a line when one is given.
---@param repo lookout.GitHubRepo
---@param sha lookout.Sha
---@param path lookout.RepoPath
---@param line integer?
---@return string
function M.blob(repo, sha, path, line)
  local url = ("%s/blob/%s/%s"):format(root(repo), sha, escape(path))
  return line and ("%s#L%d"):format(url, line) or url
end

---The compare view of a branch against its base branch (a git ref name holds no "..", so "..." is
---unambiguous).
---@param repo lookout.GitHubRepo
---@param base string
---@param branch string
---@return string
function M.compare(repo, base, branch)
  return ("%s/compare/%s...%s"):format(root(repo), escape(base), escape(branch))
end

---@param s string
---@return boolean
local function is_name(s)
  return s:find("^[A-Za-z0-9._-]+$") ~= nil and s ~= "." and s ~= ".."
end

---A review-thread URL from GitHub, parsed: nil unless it is exactly
---https://<session host>/<owner>/<name>/pull/<n>#<id> (host compared case-insensitively; no userinfo,
---port, query or extra path), rebuilt on the session's host from the parsed parts.
---@param repo lookout.GitHubRepo
---@param raw any
---@return string?
function M.thread(repo, raw)
  if type(raw) ~= "string" then
    return nil
  end
  local host, owner, name, n, id = raw:match("^https://([^/]+)/([^/]+)/([^/]+)/pull/([1-9]%d*)#([A-Za-z0-9_-]+)$")
  if not host or host:lower() ~= repo.host:lower() or not is_name(owner) or not is_name(name) then
    return nil
  end
  return ("%s/pull/%s#%s"):format(root({ host = repo.host, owner = owner, name = name }), n, id)
end

return M
