-- shell/git_dirs: which git directories a directory belongs to, over real directories and files. What the Session
-- registry makes of each answer is in init_spec.
--   outside    no `.git` above it
--   found      its git directory, and the common one its repository's worktrees share
--   fallback   a `.git` pointer or a `commondir` that cannot be followed, and why

local git_dirs = require("lookout.shell.git_dirs")
local world = require("support.world")
local write = require("support.files").write

---A directory of its own, as the real path `of` takes and answers.
---@param name string
---@return string
local function dir(name)
  return assert(vim.uv.fs_realpath(world.tmpdir("git-dirs-" .. name)))
end

---A main worktree's git directory with one linked worktree's inside it, and that worktree, as git lays them out.
---@return { main: string, git: string, linked: string, linked_git: string }
local function linked()
  local main, wt = dir("main"), dir("linked")
  local own = main .. "/.git/worktrees/wt"
  vim.fn.mkdir(own, "p")
  write(own .. "/commondir", "../..\n")
  write(wt .. "/.git", "gitdir: " .. own .. "\n")
  return { main = main, git = main .. "/.git", linked = wt, linked_git = own }
end

---The fallback `path` has, its cause holding `says`.
---@param path string
---@param says string
---@return lookout.GitDirs
local function falls_back(path, says)
  local got = git_dirs.of(path)
  eq("fallback", got.kind, vim.inspect(got))
  truthy(got.cause:find(says, 1, true), ("%q in %q"):format(says, got.cause))
  return got
end

describe("git_dirs.of", function()
  it("a directory with no .git above it is outside any repository", function()
    eq({ kind = "outside" }, git_dirs.of(dir("plain")))
  end)

  it("a worktree's git directory is its own; what it shares is the main one's, from any directory inside", function()
    local r = linked()
    vim.fn.mkdir(r.main .. "/a/b", "p")
    eq({ kind = "found", top = r.main, dir = r.git, common = r.git }, git_dirs.of(r.main .. "/a/b"))
    eq({ kind = "found", top = r.linked, dir = r.linked_git, common = r.git }, git_dirs.of(r.linked))
  end)

  it("a relative gitdir pointer is taken from the .git file's directory, as a submodule's", function()
    local r = linked()
    local sub = r.main .. "/sub"
    vim.fn.mkdir(sub)
    vim.fn.mkdir(r.git .. "/modules/sub", "p")
    write(sub .. "/.git", "gitdir: ../.git/modules/sub\n")
    local own = r.git .. "/modules/sub"
    eq({ kind = "found", top = sub, dir = own, common = own }, git_dirs.of(sub))
  end)

  it("a .git file that cannot be followed falls back with no git directory, saying which it is", function()
    local wt = dir("pointer")
    write(wt .. "/plain", "x")
    for pointer, says in pairs({
      ["not a pointer"] = 'names no git directory: "not a pointer"',
      ["gitdir: "] = "names no git directory",
      [""] = ".git is empty",
      ["gitdir: " .. wt .. "/gone"] = wt .. "/gone, which does not exist",
      ["gitdir: " .. wt .. "/plain/inside"] = wt .. "/plain/inside, which cannot be resolved (ENOTDIR",
      ["gitdir: " .. wt .. "/plain"] = wt .. "/plain, which is no directory",
    }) do
      write(wt .. "/.git", pointer == "" and "" or pointer .. "\n")
      local got = falls_back(wt, says)
      eq({ wt, nil }, { got.top, got.dir })
      eq(says:find("not exist", 1, true) ~= nil, got.cause:find("does not exist", 1, true) ~= nil, "nothing else is said not to exist")
    end
  end)

  it("a commondir that cannot be followed falls back with the worktree's own git directory, saying which it is", function()
    local r = linked()
    local commondir = r.linked_git .. "/commondir"
    for says, make in pairs({
      ["commondir: Is a directory"] = function() vim.fn.mkdir(commondir) end, -- opened, then EISDIR at the read
      ["commondir is empty"] = function() write(commondir, "") end,
      ["commondir names no directory: its first line is blank"] = function() write(commondir, "  \n") end,
      ["/nowhere, which does not exist"] = function() write(commondir, "../nowhere\n") end,
    }) do
      vim.fn.delete(commondir, "rf")
      make()
      eq(r.linked_git, falls_back(r.linked, says).dir)
    end
  end)
end)
