-- tests/support/repo.lua: the working repository, its bare origin with refs/pull/<n>/head, helpers.
local repo = require("support.repo")
local world = require("support.world")
local system = require("support.system")

---The stdout of `git <args>` (the shim on PATH), its output read whole on every Neovim.
---@param args string[]
---@return string
local function git_out(args)
  return system.run(vim.list_extend({ "git" }, args)):wait().stdout
end

describe("repo fixture", function()
  it("builds main with one commit, pushed to a bare origin that serves any SHA", function()
    local r = repo.new()
    eq("true", vim.trim(r:origin_git({ "config", "uploadpack.allowAnySHA1InWant" })))
    eq("true", vim.trim(r:origin_git({ "rev-parse", "--is-bare-repository" })))
    eq(r.origin, vim.trim(r:query({ "remote", "get-url", "origin" })))
    eq(r:rev("HEAD"), vim.trim(r:origin_git({ "rev-parse", "refs/heads/main" })))
    eq("origin/main", vim.trim(r:query({ "rev-parse", "--abbrev-ref", "main@{upstream}" })))
    eq("", r:query({ "status", "--porcelain" }))
  end)

  it("builds PR heads in the origin only: refs/pull/N/head, fetchable by SHA", function()
    local r = repo.new()
    local base = r:rev("HEAD")
    local head = r:pr_head(7, { commits = {
      { files = { ["a.lua"] = "one\n" }, message = "first" },
      { files = { ["a.lua"] = "two\n", ["README.md"] = false }, message = "second" },
    } })
    eq(head, vim.trim(r:origin_git({ "rev-parse", "refs/pull/7/head" })))
    eq(base, vim.trim(r:origin_git({ "rev-parse", head .. "~2" })))
    eq("two\n", r:origin_git({ "show", head .. ":a.lua" }))
    local _, missing = r:query({ "cat-file", "-e", head }, { allow_failure = true })
    truthy(missing ~= 0, "the working repository lacks the PR's objects until it fetches")
    r:query({ "fetch", "-q", "origin", head .. ":refs/lookout/pr/7" })
    eq(head, r:rev("refs/lookout/pr/7"))
    eq(base, r:rev("HEAD"), "HEAD untouched")
    -- a second call moves the head (a force push), and can set the PR's branch
    local moved = r:pr_head(7, { files = { ["a.lua"] = "three\n" }, branch = "feature" })
    truthy(moved ~= head)
    eq(moved, vim.trim(r:origin_git({ "rev-parse", "refs/pull/7/head" })))
    eq(moved, vim.trim(r:origin_git({ "rev-parse", "refs/heads/feature" })))
  end)

  it("gives stable SHAs: fixed identity and commit dates", function()
    local a, b = repo.new(), repo.new()
    eq(a:rev("HEAD"), b:rev("HEAD"))
    eq(a:commit({ ["x"] = "1\n" }, "x"), b:commit({ ["x"] = "1\n" }, "x"))
    eq(a:pr_head(1, { files = { y = "2\n" } }), b:pr_head(1, { files = { y = "2\n" } }))
    eq("Lookout Test <test@lookout.invalid>", vim.trim(a:query({ "log", "-1", "--format=%an <%ae>" })))
  end)

  it("commits, branches, checks out and deletes files through helpers", function()
    local r = repo.new()
    local c1 = r:commit({ ["dir/a.txt"] = "a\n", ["b.txt"] = "b\n" }, "two files")
    eq(c1, r:rev("HEAD"))
    eq("a\n", table.concat(vim.fn.readfile(r:path("dir/a.txt"), "b"), "\n"))
    local c2 = r:commit({ ["b.txt"] = false }, "delete b")
    eq("", r:query({ "ls-files", "b.txt" }))
    eq(c1, r:branch("old", c1))
    r:checkout("old")
    eq("old", vim.trim(r:query({ "branch", "--show-current" })))
    r:checkout("topic", { create = true })
    eq(c1, r:rev("topic"))
    r:checkout("main")
    eq(c2, r:rev("HEAD"))
    local up = r:add_remote("upstream")
    eq("true", vim.trim(git_out({ "-C", up, "config", "uploadpack.allowAnySHA1InWant" })))
    r:push("main", "upstream")
    local fork_head = r:pr_head(3, { remote = "upstream", files = { z = "z\n" } })
    eq(fork_head, vim.trim(git_out({ "-C", up, "rev-parse", "refs/pull/3/head" })))
  end)

  it("template: builds once per run, copies per call with remotes rewritten, each copy registered", function()
    local builds = 0
    local function build(r)
      builds = builds + 1
      r:commit({ ["t.txt"] = "template\n" }, "template")
      r:query({ "push", "-q", "origin", "main" })
      r:pr_head(2, { files = { ["t.txt"] = "pr\n" } })
    end
    local name = "harness-" .. vim.fn.rand()
    local a = world.template(name, build)
    local b = world.template(name, build)
    eq(1, builds)
    truthy(a.dir ~= b.dir and a.origin ~= b.origin)
    eq(a.origin, vim.trim(a:query({ "remote", "get-url", "origin" })))
    eq(b.origin, vim.trim(b:query({ "remote", "get-url", "origin" })))
    eq(a:rev("HEAD"), b:rev("HEAD"))
    local head = vim.trim(a:origin_git({ "rev-parse", "refs/pull/2/head" }))
    a:query({ "fetch", "-q", "origin", head .. ":refs/lookout/pr/2" })
    local _, code = b:query({ "cat-file", "-e", head }, { allow_failure = true })
    truthy(code ~= 0, "copies do not share objects fetched later")
    eq(2, #repo.registered(), "both copies registered for SC-002")
    -- a worktree in a copy points at the copy
    local wt = a:add_worktree("wt")
    eq(a:rev("HEAD"), wt:rev("HEAD"))
    truthy(vim.trim(wt:query({ "rev-parse", "--git-common-dir" })):find(a.dir, 1, true))
  end)

  it("runs the real git with Neovim's whole environment, minus the repository selectors, plus the fixed identity", function()
    local r = repo.new()
    local saved = { probe = vim.env.LOOKOUT_ENV_PROBE, index = vim.env.GIT_INDEX_FILE }
    vim.env.LOOKOUT_ENV_PROBE = "kept"
    vim.env.GIT_INDEX_FILE = "/nonexistent/index"
    -- a shell alias prints the environment git runs with, which is the one support.repo gave it
    local ok, out = pcall(r.query, r, { "-c", "alias.printenv=!env", "printenv" })
    vim.env.LOOKOUT_ENV_PROBE, vim.env.GIT_INDEX_FILE = saved.probe, saved.index
    truthy(ok, out)
    local env = {}
    for _, line in ipairs(vim.split(out, "\n", { trimempty = true })) do
      local k, v = line:match("^([^=]+)=(.*)$")
      if k then
        env[k] = v
      end
    end
    eq("kept", env.LOOKOUT_ENV_PROBE, "Neovim's environment reaches git")
    eq(vim.env.HOME, env.HOME)
    eq(nil, env.GIT_INDEX_FILE, "repository selectors are scrubbed")
    eq("Lookout Test", env.GIT_AUTHOR_NAME)
    eq("test@lookout.invalid", env.GIT_COMMITTER_EMAIL)
    eq("/dev/null", env.GIT_CONFIG_GLOBAL)
  end)

  it("copies repositories with worktrees, rewriting their links", function()
    local base = repo.new({ register = false })
    base:add_worktree("side")
    local copy = repo.copy(base, world.tmpdir("copy") .. "/c")
    local wt = copy.root .. "/side"
    local common = vim.trim(git_out({ "-C", wt, "rev-parse", "--path-format=absolute", "--git-common-dir" }))
    eq(vim.uv.fs_realpath(copy.dir .. "/.git"), vim.uv.fs_realpath(common))
  end)

  it("hands out resolved paths, as git answers them, under a temp dir reached through a symlink", function()
    local real = world.tmpdir("real")
    local link = world.tmpdir("link-parent") .. "/link"
    truthy(vim.uv.fs_symlink(real, link))
    for _, dir in ipairs({ world.tmpdir(), world.TMP }) do
      eq(vim.uv.fs_realpath(dir), dir)
    end
    local r = repo.new({ root = link .. "/r", register = false })
    eq(real .. "/r", r.root)
    eq(r.dir, vim.trim(r:query({ "rev-parse", "--show-toplevel" })))
    r:add_worktree("side")
    local copy = repo.copy(r, link .. "/copy", { register = false })
    eq(real .. "/copy", copy.root)
    local common = git_out({ "-C", copy.root .. "/side", "rev-parse", "--path-format=absolute", "--git-common-dir" })
    eq(copy.dir .. "/.git", vim.trim(common), "the copied worktree links to the copy, not the original")
  end)
end)
