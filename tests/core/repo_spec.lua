-- core/repo: GitHub remotes, the repository choice (FR-076, AD-14), review keys and the store path
-- components rendered from them (AD-4, AD-8). Pure; vim.fn.sha256 is this spec's oracle for hash8.

local repo = require("lookout.core.repo")
local result = require("lookout.core.result")

local SHA = "0123456789abcdef0123456789abcdef01234567"
local SHA2 = string.rep("ab", 20)
local SAFE = "^[A-Za-z0-9._-]+$"

local function gh(host, owner, name)
  return { host = host, owner = owner, name = name }
end

---GitFacts with the given remotes ({ name, url } pairs) and nothing else that choose reads.
local function facts(remotes, toplevel)
  local list = {}
  for _, r in ipairs(remotes) do
    list[#list + 1] = { name = r[1], url = r[2] }
  end
  return {
    toplevel = toplevel or "/work/demo",
    common_dir = (toplevel or "/work/demo") .. "/.git",
    head = { kind = "branch", name = "main", oid = SHA },
    remotes = list,
    remote_heads = {},
  }
end

local function value_of(r, what)
  truthy(r.ok, ("%s: expected ok, got %s"):format(what or "choose", vim.inspect(r.error)))
  return r.value
end

local function error_of(r, what)
  truthy(not r.ok, ("%s: expected an error, got %s"):format(what or "choose", vim.inspect(r.value)))
  return r.error
end

local function h8(s)
  return vim.fn.sha256(s):sub(1, 8)
end

local ORIGIN = { "origin", "https://github.com/lookout/demo.git" }
local UPSTREAM = { "upstream", "git@github.com:upstream-org/demo.git" }
local LOCAL = { "local", "/srv/git/demo.git" }

describe("repo.parse_url", function()
  it("parses https, ssh and scp-like GitHub URLs, with or without .git and a trailing slash", function()
    local cases = {
      ["https://github.com/lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["https://github.com/lookout/demo"] = gh("github.com", "lookout", "demo"),
      ["https://github.com/lookout/demo/"] = gh("github.com", "lookout", "demo"),
      ["https://github.com/lookout/demo.git/"] = gh("github.com", "lookout", "demo"),
      ["http://github.com/lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["git@github.com:lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["github.com:lookout/demo"] = gh("github.com", "lookout", "demo"),
      ["ssh://git@github.com/lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["git+ssh://git@github.com/lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["git://github.com/lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["https://user:tok@en@github.com/lookout/demo.git"] = gh("github.com", "lookout", "demo"),
      ["https://github.com/lookout/demo.js"] = gh("github.com", "lookout", "demo.js"),
      ["https://github.com/my_org/repo-name_2"] = gh("github.com", "my_org", "repo-name_2"),
    }
    for url, want in pairs(cases) do
      eq(want, repo.parse_url(url), url)
    end
  end)

  it("names github.com for its ssh-over-443 and www hosts, lowercases the host and keeps owner and name as written", function()
    eq(gh("github.com", "Lookout", "Demo"), repo.parse_url("ssh://git@ssh.github.com:443/Lookout/Demo.git"))
    eq(gh("github.com", "lookout", "demo"), repo.parse_url("https://www.github.com/lookout/demo"))
    eq(gh("github.com", "Lookout", "Demo"), repo.parse_url("https://GitHub.COM/Lookout/Demo.git"))
  end)

  it("parses a GitHub Enterprise host, dropping any port", function()
    eq(gh("ghe.corp.example", "team", "svc"), repo.parse_url("https://ghe.corp.example/team/svc.git"))
    eq(gh("ghe.corp.example", "team", "svc"), repo.parse_url("https://ghe.corp.example:8443/team/svc.git"))
    eq(gh("ghe.corp.example", "team", "svc"), repo.parse_url("ssh://git@ghe.corp.example:2222/team/svc.git"))
    eq(gh("ghe.corp.example", "team", "svc"), repo.parse_url("git@ghe.corp.example:team/svc.git"))
  end)

  it("answers nil for local paths, other schemes and anything that is not exactly owner/name", function()
    for _, url in ipairs({
      "",
      "/tmp/origin.git",
      "../origin.git",
      "./origin",
      "file:///tmp/lookout/demo.git",
      "ftp://github.com/lookout/demo.git",
      "https://github.com/lookout",
      "https://github.com/",
      "https://github.com",
      "https://github.com/lookout/demo/extra",
      "https://github.com/lookout/demo/pull/1",
      "git@github.com:lookout/demo/extra.git",
      "https://github.com/-lookout/demo",
      "https://github.com/.lookout/demo",
      "https://github.com/lookout/-demo",
      "https://github.com/lookout/..",
      "https://github.com/lookout/.",
      "https://github.com/lookout/.git",
      "https://github.com//demo",
      "https://github.com/lookout/demo?x=1",
      "https://github.com/lookout/demo#frag",
      "git@github.com:lookout/demo;rm -rf",
      "https://github.com/lookout/de mo",
      "https://github.com/lookout/demo\n",
      "https://-evil.com/lookout/demo",
      "https://ev il.com/lookout/demo",
      "https://[::1]/lookout/demo",
      "https:///lookout/demo",
    }) do
      eq(nil, repo.parse_url(url), vim.inspect(url))
    end
    eq(nil, repo.parse_url(nil))
    eq(nil, repo.parse_url(42))
  end)

  it("parses every URL form of a well-formed repository back to it (property)", function()
    local ALNUM = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    local function word(rand, extra)
      local chars = ALNUM .. (extra or "")
      local first = rand(1, #ALNUM)
      local out = { ALNUM:sub(first, first) }
      for i = 2, rand(1, 12) do
        local at = rand(1, #chars)
        out[i] = chars:sub(at, at)
      end
      return table.concat(out)
    end
    property(function(rand)
      local host = word(rand):lower() .. "." .. word(rand):lower()
      local name = word(rand, "._-")
      if name:sub(-4) == ".git" then
        name = name .. "x"
      end
      return { host = host, owner = word(rand, "-"), name = name, form = rand(1, 5) }
    end, function(c)
      local forms = {
        ("https://%s/%s/%s.git"):format(c.host, c.owner, c.name),
        ("https://%s/%s/%s"):format(c.host, c.owner, c.name),
        ("git@%s:%s/%s.git"):format(c.host, c.owner, c.name),
        ("ssh://git@%s:22/%s/%s.git"):format(c.host, c.owner, c.name),
        ("git://%s/%s/%s/"):format(c.host, c.owner, c.name),
      }
      eq(gh(c.host, c.owner, c.name), repo.parse_url(forms[c.form]), forms[c.form])
    end)
  end)

  it("every repository it answers holds only URL-safe host, owner and name (property)", function()
    local PIECES = { "a", "Z", "9", "-", "_", ".", "..", "/", "//", ":", "@", " ", "\0", "\n", "%", "?", "#", ";",
      "https://", "ssh://", "git@", "github.com", ".git", "\27", "é", "[", "]" }
    property(function(rand)
      local out = {}
      for i = 1, rand(1, 10) do
        out[i] = PIECES[rand(1, #PIECES)]
      end
      return table.concat(out)
    end, function(url)
      local r = repo.parse_url(url)
      if r then
        truthy(r.host:find("^[a-z0-9][a-z0-9.-]*$"), "host " .. r.host)
        truthy(r.owner:find("^[A-Za-z0-9_][A-Za-z0-9_.-]*$"), "owner " .. r.owner)
        truthy(r.name:find("^[A-Za-z0-9_.][A-Za-z0-9_.-]*$") and r.name ~= "." and r.name ~= "..", "name " .. r.name)
      end
    end)
  end)
end)

describe("repo.github_remotes", function()
  it("keeps the remotes whose URL names a GitHub repository, in order, with their parsed repository", function()
    local f = facts({ LOCAL, ORIGIN, { "bad", "https://github.com/x" }, UPSTREAM })
    eq({
      { name = "origin", repo = gh("github.com", "lookout", "demo") },
      { name = "upstream", repo = gh("github.com", "upstream-org", "demo") },
    }, repo.github_remotes(f.remotes))
  end)

  it("drops a remote whose name could read as an option or a path", function()
    eq({}, repo.github_remotes({ { name = "-x", url = ORIGIN[2] }, { name = "../x", url = ORIGIN[2] } }))
  end)

  it("answers an empty list for no remotes", function()
    eq({}, repo.github_remotes({}))
  end)
end)

describe("repo.choose", function()
  it("FR-076: uses origin when it is no fork", function()
    eq({
      reason = "origin",
      repo = gh("github.com", "lookout", "demo"),
      fetch = { kind = "remote", remote = "origin" },
    }, value_of(repo.choose(facts({ ORIGIN, UPSTREAM }), nil, nil)))
  end)

  it("FR-076: uses the local remote that points at origin's fork parent", function()
    local parent = { owner = "upstream-org", name = "demo" }
    eq({
      reason = "fork_parent",
      repo = gh("github.com", "upstream-org", "demo"),
      fetch = { kind = "remote", remote = "upstream" },
    }, value_of(repo.choose(facts({ ORIGIN, UPSTREAM }), parent, nil)))
  end)

  it("FR-076: matches the fork parent's owner and name without regard to case", function()
    local parent = { owner = "Upstream-Org", name = "DEMO" }
    eq("upstream", value_of(repo.choose(facts({ ORIGIN, UPSTREAM }), parent, nil)).fetch.remote)
  end)

  it("FR-076: uses origin when the fork parent has no local remote", function()
    local parent = { owner = "upstream-org", name = "demo" }
    local choice = value_of(repo.choose(facts({ ORIGIN, LOCAL }), parent, nil))
    eq("origin", choice.reason)
    eq(gh("github.com", "lookout", "demo"), choice.repo)
  end)

  it("FR-076: a remote on another host is not the fork parent, which lives on origin's host", function()
    local parent = { owner = "upstream-org", name = "demo" }
    local f = facts({ ORIGIN, { "upstream", "https://ghe.corp.example/upstream-org/demo.git" } })
    eq("origin", value_of(repo.choose(f, parent, nil)).reason)
  end)

  it("FR-076: a remote override wins over the fork parent", function()
    local parent = { owner = "upstream-org", name = "demo" }
    eq({
      reason = "override",
      repo = gh("github.com", "lookout", "demo"),
      fetch = { kind = "remote", remote = "origin" },
    }, value_of(repo.choose(facts({ ORIGIN, UPSTREAM }), parent, { kind = "remote", remote = "origin" })))
  end)

  it("FR-076: an owner/name override with no local remote fetches from its https URL on origin's host", function()
    eq({
      reason = "override",
      repo = gh("github.com", "mirror-org", "demo-mirror"),
      fetch = { kind = "url", url = "https://github.com/mirror-org/demo-mirror.git" },
    }, value_of(repo.choose(facts({ ORIGIN }), nil, { kind = "repo", owner = "mirror-org", name = "demo-mirror" })))
    local ghe = facts({ { "origin", "git@ghe.corp.example:team/svc.git" } })
    eq(
      { kind = "url", url = "https://ghe.corp.example/team/svc-fork.git" },
      value_of(repo.choose(ghe, nil, { kind = "repo", owner = "team", name = "svc-fork" })).fetch
    )
  end)

  it("FR-076: an owner/name override that a local remote points at fetches through that remote", function()
    local choice = value_of(repo.choose(facts({ ORIGIN, UPSTREAM }), nil, { kind = "repo", owner = "Upstream-Org", name = "demo" }))
    eq("override", choice.reason)
    eq(gh("github.com", "upstream-org", "demo"), choice.repo)
    eq({ kind = "remote", remote = "upstream" }, choice.fetch)
  end)

  it("FR-076: an owner/name override needs no GitHub origin; its host is then github.com", function()
    local choice = value_of(repo.choose(facts({ LOCAL }), nil, { kind = "repo", owner = "mirror-org", name = "demo" }))
    eq(gh("github.com", "mirror-org", "demo"), choice.repo)
  end)

  it("FR-076: an override naming no GitHub remote, or an unusable owner/name, is local_failed{op = repo.override}", function()
    for _, o in ipairs({
      { kind = "remote", remote = "nope" },
      { kind = "remote", remote = "local" },
      { kind = "repo", owner = "-x", name = "demo" },
      { kind = "repo", owner = "a", name = "../b" },
    }) do
      local e = error_of(repo.choose(facts({ ORIGIN, LOCAL }), nil, o), vim.inspect(o))
      eq("local_failed", e.kind)
      eq("repo.override", e.op)
      eq("loud", result.split(e).kind)
      truthy(result.describe(e):find("repos setting", 1, true), result.describe(e))
    end
  end)

  it("FR-073: without a GitHub origin and no override, answers the quiet no_github_remote naming every remote", function()
    local e = error_of(repo.choose(facts({ LOCAL, UPSTREAM }), nil, nil))
    eq({ kind = "no_github_remote", remotes = { "local", "upstream" } }, e)
    eq("quiet", result.split(e).kind)
    eq({ kind = "no_github_remote", remotes = {} }, error_of(repo.choose(facts({}), { owner = "a", name = "b" }, nil)))
  end)

  it("ignores a fork parent whose owner or name is unusable and keeps origin", function()
    eq("origin", value_of(repo.choose(facts({ ORIGIN, UPSTREAM }), { owner = "../x", name = "demo" }, nil)).reason)
  end)
end)

describe("repo.override_for", function()
  it("FR-076: answers nil when no repos setting names this checkout", function()
    eq(nil, value_of(repo.override_for({}, facts({ ORIGIN }))))
    eq(nil, value_of(repo.override_for({ ["/elsewhere"] = "origin", ["other/repo"] = "origin" }, facts({ ORIGIN }))))
  end)

  it("FR-076: finds the setting by the checkout's toplevel, a trailing slash allowed", function()
    local f = facts({ ORIGIN, UPSTREAM }, "/work/demo")
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for({ ["/work/demo"] = "upstream" }, f)))
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for({ ["/work/demo/"] = "upstream" }, f)))
  end)

  it("FR-076: finds the setting by origin's owner/name, without regard to case", function()
    local f = facts({ ORIGIN })
    eq(
      { kind = "repo", owner = "mirror-org", name = "demo-mirror" },
      value_of(repo.override_for({ ["Lookout/Demo"] = "mirror-org/demo-mirror" }, f))
    )
  end)

  it("FR-076: the toplevel setting wins over the owner/name one", function()
    local f = facts({ ORIGIN, UPSTREAM }, "/work/demo")
    local repos = { ["lookout/demo"] = "origin", ["/work/demo"] = "upstream" }
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for(repos, f)))
  end)

  it("FR-076: a value naming a configured remote is that remote, even one spelled like owner/name", function()
    local f = facts({ ORIGIN, { "team/mirror", "https://github.com/team/mirror.git" } })
    eq({ kind = "remote", remote = "team/mirror" }, value_of(repo.override_for({ ["/work/demo"] = "team/mirror" }, f)))
  end)

  it("FR-076: any other remote-shaped value is a remote, which choose then refuses", function()
    local f = facts({ ORIGIN })
    local o = value_of(repo.override_for({ ["/work/demo"] = "missing" }, f))
    eq({ kind = "remote", remote = "missing" }, o)
    eq("repo.override", error_of(repo.choose(f, nil, o)).op)
  end)

  it("FR-076: a value that is neither a remote name nor owner/name is local_failed{op = repo.override}", function()
    for _, v in ipairs({ "a b", "-origin", "a/b/c/../d", "" }) do
      local e = error_of(repo.override_for({ ["/work/demo"] = v }, facts({ ORIGIN })), vim.inspect(v))
      eq("local_failed", e.kind)
      eq("repo.override", e.op)
    end
  end)

  it("FR-076: an owner/name key spelled exactly as origin's wins over its other spellings", function()
    local f = facts({ ORIGIN, UPSTREAM })
    -- origin's URL spells it lookout/demo; both insertion orders answer the exact spelling
    local a = { ["Lookout/Demo"] = "origin" }
    a["lookout/demo"] = "upstream"
    local b = { ["lookout/demo"] = "upstream" }
    b["Lookout/Demo"] = "origin"
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for(a, f)))
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for(b, f)))
  end)

  it("FR-076: other spellings of origin's owner/name that agree are that one setting", function()
    local f = facts({ ORIGIN, UPSTREAM })
    local repos = { ["Lookout/Demo"] = "upstream", ["LOOKOUT/DEMO"] = "upstream" }
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for(repos, f)))
  end)

  it("FR-076: other spellings of origin's owner/name that disagree are local_failed{op = repo.override} naming both", function()
    local f = facts({ ORIGIN, UPSTREAM })
    local e = error_of(repo.override_for({ ["Lookout/Demo"] = "origin", ["LOOKOUT/DEMO"] = "upstream" }, f))
    eq("local_failed", e.kind)
    eq("repo.override", e.op)
    truthy(e.detail:find("Lookout/Demo", 1, true), e.detail)
    truthy(e.detail:find("LOOKOUT/DEMO", 1, true), e.detail)
  end)

  it("FR-076: the toplevel setting wins over disagreeing owner/name spellings", function()
    local f = facts({ ORIGIN, UPSTREAM }, "/work/demo")
    local repos = { ["Lookout/Demo"] = "origin", ["LOOKOUT/DEMO"] = "upstream", ["/work/demo"] = "upstream" }
    eq({ kind = "remote", remote = "upstream" }, value_of(repo.override_for(repos, f)))
  end)

  it("FR-076: the answer is independent of the setting's insertion order (property)", function()
    local SLUG = "lookout/demo"
    local VALUES = { "origin", "upstream", "mirror-org/demo-mirror" }
    local NOISE = { "/elsewhere", "other/repo", "lookout/demo2", "xlookout/demo", "Other/Repo" }
    local function spelling(rand)
      return (SLUG:gsub("%a", function(c)
        return rand(0, 1) == 0 and c or c:upper()
      end))
    end
    local function shuffled(rand, list)
      local out = vim.deepcopy(list)
      for i = #out, 2, -1 do
        local j = rand(1, i)
        out[i], out[j] = out[j], out[i]
      end
      return out
    end
    property(function(rand)
      local entries, seen = {}, {}
      for _ = 1, rand(0, 6) do
        local key = rand(0, 3) == 0 and NOISE[rand(1, #NOISE)] or spelling(rand)
        if not seen[key] then
          seen[key] = true
          entries[#entries + 1] = { key, VALUES[rand(1, #VALUES)] }
        end
      end
      return { one = shuffled(rand, entries), other = shuffled(rand, entries) }
    end, function(c)
      local function table_of(entries)
        local t = {}
        for _, e in ipairs(entries) do
          t[e[1]] = e[2]
        end
        return t
      end
      local f = facts({ ORIGIN, UPSTREAM })
      local one = repo.override_for(table_of(c.one), f)
      eq(one, repo.override_for(table_of(c.other), f), vim.inspect(c))
      -- the oracle: the exact spelling, else the one value its other spellings agree on, else refused
      local exact, values = nil, {}
      for _, e in ipairs(c.one) do
        if e[1] == SLUG then
          exact = e[2]
        elseif e[1]:lower() == SLUG then
          values[e[2]] = true
        end
      end
      local distinct = vim.tbl_keys(values)
      if exact == nil and #distinct > 1 then
        eq("repo.override", error_of(one, vim.inspect(c)).op)
      else
        local text, want = exact or distinct[1], nil
        if text == "mirror-org/demo-mirror" then
          want = { kind = "repo", owner = "mirror-org", name = "demo-mirror" }
        elseif text then
          want = { kind = "remote", remote = text }
        end
        eq(want, value_of(one, vim.inspect(c)))
      end
    end)
  end)
end)

describe("repo.review_key", function()
  local core = { number = 142, head_oid = SHA, base_oid = SHA2 }

  it("keys every PR state by its number, so a review keeps its state across merge and close", function()
    eq({ kind = "pr", n = 142 }, repo.review_key({ kind = "open_pr", pr = core, mode = { kind = "snapshot" } }))
    eq({ kind = "pr", n = 142 }, repo.review_key({ kind = "merged_pr", pr = core, merged_by = { kind = "unknown" }, merged_at = 1 }))
    eq({ kind = "pr", n = 142 }, repo.review_key({ kind = "closed_pr", pr = core, closed_by = { kind = "unknown" }, closed_at = 1 }))
  end)

  it("keys a commit by its sha", function()
    eq({ kind = "commit", sha = SHA }, repo.review_key({ kind = "commit", sha = SHA, subject = "s", message = "s", author = "a" }))
  end)

  it("keys a branch review by the branch name and 8 hex of its SHA-256", function()
    local t = { kind = "branch", head = { kind = "branch", name = "feature/auth", oid = SHA }, base_branch = "main", merge_base = SHA2, root = "/w" }
    eq({ kind = "branch", name = "feature/auth", hash8 = h8("feature/auth") }, repo.review_key(t))
  end)

  it("keys a branch review of a detached HEAD by its commit: no branch name stands for it", function()
    local t = { kind = "branch", head = { kind = "detached", oid = SHA }, base_branch = "main", merge_base = SHA2, root = "/w" }
    eq({ kind = "commit", sha = SHA }, repo.review_key(t))
  end)

  it("keys a catch-up by its branch, the branch's hash8 and its from point", function()
    local t = { kind = "since_last_look", branch = "main", from = SHA2, to = SHA, groups = {} }
    eq({ kind = "since", branch = "main", hash8 = h8("main"), from = SHA2 }, repo.review_key(t))
  end)

  it("raises on a target kind outside ReviewTarget", function()
    truthy(not pcall(repo.review_key, { kind = "nope" }))
  end)
end)

describe("repo.key_string", function()
  it("renders each key as one store path component", function()
    eq("pr-142", repo.key_string({ kind = "pr", n = 142 }))
    eq("commit-" .. SHA, repo.key_string({ kind = "commit", sha = SHA }))
    eq("branch-feature_auth-" .. h8("feature/auth"), repo.key_string({ kind = "branch", name = "feature/auth", hash8 = h8("feature/auth") }))
    eq(("since-main-%s-%s"):format(h8("main"), SHA2), repo.key_string({ kind = "since", branch = "main", hash8 = h8("main"), from = SHA2 }))
  end)

  it("tells apart branches whose names render alike, through their hash8", function()
    local a = repo.key_string(repo.review_key({ kind = "branch", head = { kind = "branch", name = "feature/a", oid = SHA }, base_branch = "main", merge_base = SHA, root = "/" }))
    local b = repo.key_string(repo.review_key({ kind = "branch", head = { kind = "branch", name = "feature_a", oid = SHA }, base_branch = "main", merge_base = SHA, root = "/" }))
    truthy(a ~= b, a .. " vs " .. b)
  end)

  it("bounds a long branch name, keeping the component a valid file name", function()
    local name = string.rep("x", 300)
    local s = repo.key_string({ kind = "branch", name = name, hash8 = h8(name) })
    truthy(#s <= 100, "length " .. #s)
    truthy(vim.endswith(s, h8(name)))
  end)

  it("raises on a key whose fields would leave [A-Za-z0-9._-]", function()
    for _, k in ipairs({
      { kind = "commit", sha = "../../etc" },
      { kind = "pr", n = 1.5 },
      { kind = "pr", n = "1/2" },
      { kind = "branch", name = "a", hash8 = "zz/zz" },
      { kind = "since", branch = "a", hash8 = h8("a"), from = "x y" },
      { kind = "nope" },
    }) do
      truthy(not pcall(repo.key_string, k), vim.inspect(k))
    end
  end)

  it("renders a commit key's sha lowercase, so one commit has one component", function()
    eq("commit-" .. SHA, repo.key_string({ kind = "commit", sha = SHA:upper() }))
  end)

  it("raises on a forged commit key whose sha is abbreviated", function()
    truthy(not pcall(repo.key_string, { kind = "commit", sha = SHA:sub(1, 12) }))
  end)

  it("raises on a forged commit key whose sha is 40 characters but not hex", function()
    truthy(not pcall(repo.key_string, { kind = "commit", sha = string.rep("z", 40) }))
  end)

  it("raises on a forged commit key without a sha", function()
    truthy(not pcall(repo.key_string, { kind = "commit" }))
  end)

  it("raises on a forged pr key whose number is not a pull request number", function()
    for _, n in ipairs({ 0, -1, 2 ^ 31 }) do
      truthy(not pcall(repo.key_string, { kind = "pr", n = n }), tostring(n))
    end
  end)

  it("raises on a forged branch key whose hash8 is not the name's", function()
    truthy(not pcall(repo.key_string, { kind = "branch", name = "feature/a", hash8 = h8("feature_a") }))
  end)

  it("raises on a forged branch key whose hash8 is the name's in another case", function()
    truthy(not pcall(repo.key_string, { kind = "branch", name = "main", hash8 = h8("main"):upper() }))
  end)

  it("raises on a forged branch key without a name", function()
    truthy(not pcall(repo.key_string, { kind = "branch", hash8 = h8("") }))
  end)

  it("raises on a forged since key whose hash8 is not the branch's", function()
    truthy(not pcall(repo.key_string, { kind = "since", branch = "main", hash8 = h8("master"), from = SHA }))
  end)

  it("raises on a forged since key whose from point is no full sha", function()
    truthy(not pcall(repo.key_string, { kind = "since", branch = "main", hash8 = h8("main"), from = SHA:sub(1, 7) }))
  end)

  it("raises on any branch or since key whose hash8 differs from its name's (property)", function()
    local HEX = "0123456789abcdef"
    property(function(rand)
      local name = ({ "main", "feature/auth", "a_b", "x.y-z" })[rand(1, 4)]
      local hash8 = h8(name)
      if rand(0, 1) == 1 then
        -- change one hex digit of the true hash8
        local at, digit = rand(1, 8), rand(1, 16)
        hash8 = hash8:sub(1, at - 1) .. HEX:sub(digit, digit) .. hash8:sub(at + 1)
      end
      return { name = name, hash8 = hash8, since = rand(0, 1) == 1 }
    end, function(c)
      local key = c.since and { kind = "since", branch = c.name, hash8 = c.hash8, from = SHA }
        or { kind = "branch", name = c.name, hash8 = c.hash8 }
      eq(c.hash8 == h8(c.name), (pcall(repo.key_string, key)), vim.inspect(c))
    end)
  end)

  it("renders any branch name as a safe, kind-prefixed component; distinct names stay distinct (property)", function()
    local PIECES = { "a", "Z", "9", "-", "_", ".", "..", "/", " ", "\0", "\n", "\27", "é", "~", "^", ":", "@{", "*", "[" }
    local function name(rand)
      local out = {}
      for i = 1, rand(1, 12) do
        out[i] = PIECES[rand(1, #PIECES)]
      end
      return table.concat(out)
    end
    property(function(rand)
      return { name(rand), name(rand) }
    end, function(c)
      local strings = {}
      for i, n in ipairs(c) do
        local branch = repo.review_key({ kind = "branch", head = { kind = "branch", name = n, oid = SHA }, base_branch = "m", merge_base = SHA, root = "/" })
        local since = repo.review_key({ kind = "since_last_look", branch = n, from = SHA, to = SHA, groups = {} })
        for _, key in ipairs({ branch, since }) do
          local s = repo.key_string(key)
          truthy(s:find(SAFE), vim.inspect(s))
          truthy(vim.startswith(s, key.kind .. "-"), s)
          truthy(s ~= "." and s ~= "..", s)
        end
        strings[i] = repo.key_string(branch)
      end
      if c[1] ~= c[2] then
        truthy(strings[1] ~= strings[2], vim.inspect(c))
      end
    end)
  end)
end)

describe("repo.repo_key", function()
  it("renders a repository as one store path component, the same for every spelling of its case", function()
    local k = repo.repo_key(gh("github.com", "lookout", "demo"))
    eq("github.com_lookout_demo-" .. h8("github.com/lookout/demo"), k)
    eq(k, repo.repo_key(gh("github.com", "Lookout", "DEMO")))
    truthy(k:find(SAFE))
  end)

  it("tells apart repositories whose parts render alike", function()
    truthy(repo.repo_key(gh("h.io", "a_b", "c")) ~= repo.repo_key(gh("h.io", "a", "b_c")))
  end)
end)
