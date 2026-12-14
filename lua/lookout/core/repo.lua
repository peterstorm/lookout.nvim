-- core/repo: the GitHub repository a checkout talks to, and the store path components of its reviews
-- (FR-076, AD-4, AD-8, AD-14). Pure. Types: lua/lookout/types/target.lua (GitHubRepo, GitRemote,
-- GitHubRemote, GitFacts, RepoOverride, RepoChoice); lookout.ReviewKey is CT-8's (types/store.lua).
--
--   parse_url       a remote URL (https, http, ssh, git, scp-like) -> GitHubRepo, nil for anything else.
--                   Any host is accepted, since GitHub Enterprise runs on any host; other forges are out
--                   of scope (OOS-003) and gh answers for a host it does not know.
--   github_remotes  the remotes whose URL names a GitHub repository, in order
--   override_for    the `repos` setting (FR-076) for this checkout, by toplevel or origin's owner/name
--   choose          the override, else the local remote of origin's fork parent, else origin
--   review_key      ReviewTarget -> ReviewKey; key_string and repo_key render store path components over
--                   [A-Za-z0-9._-], branch-derived ones with 8 hex of the branch name's SHA-256;
--                   key_string refuses (raises on) a key review_key could not have built.

local path = require("lookout.core.path")
local result = require("lookout.core.result")
local sha256 = require("lookout.core.sha256")

local M = {}

local SCHEMES = { https = true, http = true, ssh = true, git = true, ["git+ssh"] = true, ["ssh+git"] = true }

---@param s string
---@return string
local function hash8(s)
  return sha256.hex(s):sub(1, 8)
end

---A host, lowercased; github.com's own subdomains (ssh.github.com for ssh over 443, www) are github.com.
---@param host string
---@return string?
local function host_of(host)
  host = host:lower()
  if not host:find("^[a-z0-9][a-z0-9.-]*$") then
    return nil
  end
  return vim.endswith(host, ".github.com") and "github.com" or host
end

---Whether owner and name can name a GitHub repository. Owner: GitHub's [A-Za-z0-9-] plus "_" and "."
---(GitHub Enterprise logins), not led by "-" or "."; name: [A-Za-z0-9._-], not led by "-", not "." or
---"..". So each part is safe in a URL, a GraphQL variable and argv.
---@param owner string
---@param name string
---@return boolean
local function repo_parts(owner, name)
  return owner:find("^[A-Za-z0-9_][A-Za-z0-9_.-]*$") ~= nil
    and name:find("^[A-Za-z0-9_.][A-Za-z0-9_.-]*$") ~= nil
    and name ~= "."
    and name ~= ".."
end

---A GitHubRepo from its parts, or nil when they could not name one; every GitHubRepo is built here.
---@param host string
---@param owner string
---@param name string
---@return lookout.GitHubRepo?
local function make_repo(host, owner, name)
  local h = host_of(host)
  if not h or not repo_parts(owner, name) then
    return nil
  end
  return { host = h, owner = owner, name = name }
end

---`owner/name` (an optional ".git" and trailing slashes dropped) on `host`.
---@param host string
---@param repo_path string
---@return lookout.GitHubRepo?
local function from_path(host, repo_path)
  local owner, name = repo_path:gsub("/+$", ""):match("^([^/]+)/([^/]+)$")
  if not owner then
    return nil
  end
  return make_repo(host, owner, (name:gsub("%.git$", "")))
end

---The repository a remote URL names, or nil when it names no GitHub repository.
---@param url any
---@return lookout.GitHubRepo?
function M.parse_url(url)
  if type(url) ~= "string" then
    return nil
  end
  local scheme, rest = url:match("^([%w+.-]+)://(.*)$")
  if scheme then
    local authority, repo_path = rest:match("^([^/]+)/(.*)$")
    if not SCHEMES[scheme:lower()] or not authority then
      return nil
    end
    -- user and password before the last "@"; a port after the host
    return from_path((authority:gsub("^.*@", ""):gsub(":%d*$", "")), repo_path)
  end
  -- scp-like `[user@]host:owner/name`: no "/" before the colon, or git reads a local path
  local host, repo_path = url:match("^([^/:]+):/?(.*)$")
  return host and from_path((host:gsub("^.*@", "")), repo_path)
end

---@param remotes lookout.GitRemote[]
---@return lookout.GitHubRemote[]
function M.github_remotes(remotes)
  local out = {}
  for _, r in ipairs(remotes) do
    local repo = M.parse_url(r.url)
    if repo and path.remote_name(r.name).ok then
      out[#out + 1] = { name = r.name, repo = repo }
    end
  end
  return out
end

---GitHub repository names ignore case.
---@param a lookout.GitHubRepo
---@param b lookout.GitHubRepo
---@return boolean
local function same_repo(a, b)
  return a.host == b.host and a.owner:lower() == b.owner:lower() and a.name:lower() == b.name:lower()
end

---@param remotes lookout.GitHubRemote[]
---@param pred fun(r: lookout.GitHubRemote): boolean
---@return lookout.GitHubRemote?
local function find(remotes, pred)
  for _, r in ipairs(remotes) do
    if pred(r) then
      return r
    end
  end
end

---@param remotes lookout.GitHubRemote[]
---@param name string
---@return lookout.GitHubRemote?
local function named(remotes, name)
  return find(remotes, function(r)
    return r.name == name
  end)
end

---@param remotes lookout.GitHubRemote[]
---@param repo lookout.GitHubRepo
---@return lookout.GitHubRemote?
local function pointing_at(remotes, repo)
  return find(remotes, function(r)
    return same_repo(r.repo, repo)
  end)
end

---@param detail string
---@return lookout.Err
local function override_failed(detail)
  return result.err({ kind = "local_failed", op = "repo.override", detail = "the repos setting " .. detail })
end

---Origin's `owner/name` entry of the `repos` setting: the key spelled as origin's URL spells it, else the
---one value its other spellings agree on; nil when none names it. Spellings that disagree are refused,
---naming two of them, so the answer never rests on the table's iteration order.
---@param repos table<string, string>
---@param origin lookout.GitHubRemote
---@return lookout.Result<string?>
local function slug_entry(repos, origin)
  local slug = origin.repo.owner .. "/" .. origin.repo.name
  if repos[slug] ~= nil then
    return result.ok(repos[slug])
  end
  local keys = {}
  for key in pairs(repos) do
    if key:lower() == slug:lower() then
      keys[#keys + 1] = key
    end
  end
  table.sort(keys)
  for i = 2, #keys do
    if repos[keys[i]] ~= repos[keys[1]] then
      return override_failed(("names %s as both %s and %s, with different values"):format(slug, keys[1], keys[i]))
    end
  end
  return result.ok(keys[1] and repos[keys[1]])
end

---The `repos` setting for this checkout: its toplevel's entry (a trailing slash allowed), else origin's
---`owner/name` entry (slug_entry); nil when neither has one. A value naming a configured remote is that
---remote; else `owner/name` is that repository; else a remote-shaped value is a remote, which choose
---refuses when no GitHub remote has its name.
---@param repos table<string, string>
---@param facts lookout.GitFacts
---@return lookout.Result<lookout.RepoOverride?>
function M.override_for(repos, facts)
  local text = repos[facts.toplevel] or repos[facts.toplevel .. "/"]
  local origin = named(M.github_remotes(facts.remotes), "origin")
  if text == nil and origin then
    local entry = slug_entry(repos, origin)
    if not entry.ok then
      return entry
    end
    text = entry.value
  end
  if text == nil then
    return result.ok(nil)
  end
  for _, r in ipairs(facts.remotes) do
    if r.name == text then
      return result.ok({ kind = "remote", remote = text })
    end
  end
  local owner, name = text:match("^([^/]+)/([^/]+)$")
  if owner and repo_parts(owner, name) then
    return result.ok({ kind = "repo", owner = owner, name = name })
  end
  if path.remote_name(text).ok then
    return result.ok({ kind = "remote", remote = text })
  end
  return override_failed(("for %s is neither a remote name nor owner/name: %s"):format(facts.toplevel, text))
end

---@param r lookout.GitHubRemote
---@return lookout.RemoteFetch
local function through(r)
  return { kind = "remote", remote = r.name }
end

---@param remotes lookout.GitHubRemote[]
---@param origin lookout.GitHubRemote?
---@param override lookout.RepoOverride
---@return lookout.Result<lookout.RepoChoice>
local function overridden(remotes, origin, override)
  if override.kind == "remote" then
    local r = named(remotes, override.remote)
    if not r then
      return override_failed(("names remote %s, which is not a GitHub remote of this checkout"):format(override.remote))
    end
    return result.ok({ reason = "override", repo = r.repo, fetch = through(r) })
  end
  local repo = make_repo(origin and origin.repo.host or "github.com", override.owner, override.name)
  if not repo then
    return override_failed(("names %s/%s, which is not a GitHub repository"):format(override.owner, override.name))
  end
  local r = pointing_at(remotes, repo)
  if r then
    return result.ok({ reason = "override", repo = r.repo, fetch = through(r) })
  end
  local url = ("https://%s/%s/%s.git"):format(repo.host, repo.owner, repo.name)
  return result.ok({ reason = "override", repo = repo, fetch = { kind = "url", url = url } })
end

---The repository lookout talks to (FR-076): the override; else the local remote pointing at origin's
---fork parent (on origin's host); else origin. Without a GitHub origin or an override: no_github_remote,
---naming every configured remote.
---@param facts lookout.GitFacts
---@param parent lookout.ForkParent?
---@param override lookout.RepoOverride?
---@return lookout.Result<lookout.RepoChoice>
function M.choose(facts, parent, override)
  local remotes = M.github_remotes(facts.remotes)
  local origin = named(remotes, "origin")
  if override then
    return overridden(remotes, origin, override)
  end
  if not origin then
    local names = vim.tbl_map(function(r)
      return r.name
    end, facts.remotes)
    return result.err({ kind = "no_github_remote", remotes = names })
  end
  local parent_repo = parent and make_repo(origin.repo.host, parent.owner, parent.name)
  local fork = parent_repo and pointing_at(remotes, parent_repo)
  if fork then
    return result.ok({ reason = "fork_parent", repo = fork.repo, fetch = through(fork) })
  end
  return result.ok({ reason = "origin", repo = origin.repo, fetch = through(origin) })
end

---@param t lookout.PrTarget
---@return lookout.ReviewKey
local function pr_key(t)
  return { kind = "pr", n = t.pr.number }
end

---ReviewTarget kind -> its key. Every PR state shares the PR's key, so drafts and viewed marks outlive
---a merge or close; a detached HEAD has no branch name, so its branch review is keyed by its commit.
---@type table<lookout.ReviewTargetKind, fun(t: lookout.ReviewTarget): lookout.ReviewKey>
local KEY_OF = {
  open_pr = pr_key,
  merged_pr = pr_key,
  closed_pr = pr_key,
  commit = function(t)
    return { kind = "commit", sha = t.sha }
  end,
  since_last_look = function(t)
    return { kind = "since", branch = t.branch, hash8 = hash8(t.branch), from = t.from }
  end,
  branch = function(t)
    if t.head.kind == "branch" then
      return { kind = "branch", name = t.head.name, hash8 = hash8(t.head.name) }
    end
    return { kind = "commit", sha = t.head.oid }
  end,
}

---The key a review's state is stored under; the only builder of lookout.ReviewKey.
---@param target lookout.ReviewTarget
---@return lookout.ReviewKey
function M.review_key(target)
  local key_of = KEY_OF[target.kind]
  if not key_of then
    error("review target kind outside ReviewTarget: " .. tostring(target.kind), 2)
  end
  return key_of(target)
end

local SLUG_MAX = 64

---A branch name as file-name characters: each byte outside [A-Za-z0-9._-] becomes "_", the whole cut
---to SLUG_MAX bytes. Lossy; the key's hash8 keeps distinct names apart.
---@param name string
---@return string
local function slug(name)
  return (name:gsub("[^A-Za-z0-9._-]", "_"):sub(1, SLUG_MAX))
end

---Whether `h` is the hash8 review_key computes from `name`.
---@param name any
---@param h any
---@return boolean
local function hash8_of(name, h)
  return type(name) == "string" and h == hash8(name)
end

---ReviewKey kind -> its rendering, or nil and what marks the key as one review_key did not build.
---Each field is parsed (pr_number, a full sha lowercased, a hash8 equal to the name's), so every
---rendering is over [A-Za-z0-9._-].
---@type table<string, fun(k: lookout.ReviewKey): string?, string?>
local RENDER = {
  pr = function(k)
    local n = path.pr_number(k.n)
    if not n.ok then
      return nil, "n is no pull request number"
    end
    return ("pr-%d"):format(n.value)
  end,
  commit = function(k)
    local sha = path.sha(k.sha)
    if not sha.ok then
      return nil, "sha is no full object id"
    end
    return "commit-" .. sha.value
  end,
  branch = function(k)
    if not hash8_of(k.name, k.hash8) then
      return nil, "hash8 is not its name's"
    end
    return ("branch-%s-%s"):format(slug(k.name), k.hash8)
  end,
  since = function(k)
    if not hash8_of(k.branch, k.hash8) then
      return nil, "hash8 is not its branch's"
    end
    local from = path.sha(k.from)
    if not from.ok then
      return nil, "from is no full object id"
    end
    return ("since-%s-%s-%s"):format(slug(k.branch), k.hash8, from.value)
  end,
}

---A key as one store path component over [A-Za-z0-9._-], led by its kind (`pr-142`,
---`branch-feature_auth-1a2b3c4d`); the only renderer of lookout.ReviewKey. A key review_key could not
---have built (an unknown kind, an abbreviated or non-hex sha, a hash8 not computed from its name) is a
---forgery: a defect, raised.
---@param key lookout.ReviewKey
---@return string
function M.key_string(key)
  local render = RENDER[key.kind]
  if not render then
    error("review key kind outside ReviewKey: " .. tostring(key.kind), 2)
  end
  local s, forged = render(key)
  if not s then
    error(("forged review key, %s: %s"):format(forged, vim.inspect(key)), 2)
  end
  return s
end

---A repository as one path component over [A-Za-z0-9._-] (`github.com_lookout_demo-1a2b3c4d`),
---lowercased since GitHub ignores case; the hash8 of `host/owner/name` keeps apart repositories whose
---parts join alike (owner `a_b` name `c`, owner `a` name `b_c`).
---@param repo lookout.GitHubRepo
---@return string
function M.repo_key(repo)
  local host, owner, name = repo.host:lower(), repo.owner:lower(), repo.name:lower()
  return ("%s_%s_%s-%s"):format(host, owner, name, hash8(("%s/%s/%s"):format(host, owner, name)))
end

return M
