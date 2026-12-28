-- core/private_checkouts: the directories of lookout's private checkouts, by repository and PR (AD-14, FR-106). Pure.

local gitcmd = require("lookout.core.gitcmd")
local private_checkouts = require("lookout.core.private_checkouts")
local repo = require("lookout.core.repo")

local COMMON = "/home/u/demo/.git"
local DEMO = { host = "github.com", owner = "lookout", name = "demo" }
local FORK = { host = "github.com", owner = "fork", name = "demo" }
local OID = ("ab"):rep(20)

---@param dir string
---@param over table?
---@return lookout.WorktreeEntry
local function entry(dir, over)
  return vim.tbl_extend("force", { dir = dir, head = OID, prunable = false }, over or {})
end

describe("private_checkouts.dir", function()
  it("is <common>/lookout/worktrees/<repo-key>-<n>, a directory gitcmd adds a worktree at", function()
    local dir = private_checkouts.dir(COMMON, DEMO, 142)
    eq(COMMON .. "/lookout/worktrees/" .. repo.repo_key(DEMO) .. "-142", dir)
    eq(true, vim.startswith(dir, private_checkouts.root(COMMON)))
    eq(COMMON, private_checkouts.common_of(dir))
    eq(true, gitcmd.worktree_add(COMMON, dir, OID).ok)
  end)

  it("common_of answers nothing for a directory that is no private checkout's", function()
    for _, dir in ipairs({ "/home/u/demo", COMMON, private_checkouts.root(COMMON), private_checkouts.root(COMMON) .. "a/b" }) do
      eq(nil, private_checkouts.common_of(dir), dir)
    end
  end)
end)

describe("private_checkouts.among", function()
  it("answers this repository's in PR order: not the user's worktrees, another repository's or another clone's", function()
    local function dir(repository, n)
      return private_checkouts.dir(COMMON, repository, n)
    end
    eq({
      { pr = 2, dir = dir(DEMO, 2), head = OID, gone = true },
      { pr = 10, dir = dir(DEMO, 10), gone = false },
    }, private_checkouts.among(COMMON, DEMO, {
      entry("/home/u/demo"),
      { dir = dir(DEMO, 10), prunable = false },
      entry(dir(FORK, 3)),
      entry(dir(DEMO, 2), { prunable = true }),
      entry(private_checkouts.dir("/home/u/other/.git", DEMO, 4)),
      entry(dir(DEMO, 5) .. "/nested"),
      entry(private_checkouts.root(COMMON) .. repo.repo_key(DEMO) .. "-05"),
      entry(private_checkouts.root(COMMON) .. repo.repo_key(DEMO) .. "-"),
    }))
  end)

  it("property: finds each checkout by the directory it was given, whatever the PR", function()
    property(function(rand)
      return rand(1, 2 ^ 31 - 1)
    end, function(n)
      local found = private_checkouts.among(COMMON, DEMO, { entry(private_checkouts.dir(COMMON, DEMO, n)) })
      eq({ n }, vim.tbl_map(function(c)
        return c.pr
      end, found))
    end)
  end)
end)
