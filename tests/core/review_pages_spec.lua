-- core/review_pages: the GitHub page gx opens. Pure: what the tab shows and where the key was pressed in; a page
-- out, or the working tree's file whose page at the last commit is still to be found.

local review_pages = require("lookout.core.review_pages")
local gen = require("support.gen")
local results = require("support.results")
local sha = results.sha

local R = { host = "github.com", owner = "o", name = "r" }
local URL = "https://github.com/o/r/"
local BASE, HEAD, TIP = sha(1), sha(2), sha(3)
local COMMITS = { kind = "commits", base = BASE, head = HEAD }
local WORKTREE = { kind = "worktree", base = BASE, root = "/repo" }
local PR = { kind = "open_pr", pr = { number = 7, base_oid = BASE, head_oid = HEAD } }
local BRANCH = { kind = "branch", merge_base = BASE, base_branch = "main", root = "/repo", head = { kind = "branch", name = "topic", oid = TIP } }

local function url(path)
  return { kind = "url", url = URL .. path }
end

describe("review_pages.of_target", function()
  it("is the PR, the commit, or what a catch-up or a branch compares", function()
    eq(URL .. "pull/7", review_pages.of_target(R, PR))
    eq(URL .. "commit/" .. HEAD, review_pages.of_target(R, { kind = "commit", sha = HEAD }))
    eq(URL .. "compare/" .. BASE .. "..." .. HEAD, review_pages.of_target(R, { kind = "since_last_look", from = BASE, to = HEAD }))
    eq(URL .. "compare/main...topic", review_pages.of_target(R, BRANCH))
    local detached = vim.tbl_extend("force", BRANCH, { head = { kind = "detached", oid = TIP } })
    eq(URL .. "commit/" .. TIP, review_pages.of_target(R, detached), "no branch to compare")
  end)
end)

describe("review_pages.of_pane", function()
  local FILE = { path = "new.lua", base = BASE, base_path = "old.lua", lines = { "a", "b", "c" }, deleted = false }

  local function of_pane(span, at, file)
    return review_pages.of_pane(R, file or FILE, span, vim.tbl_extend("keep", at, { kind = "object" }))
  end

  it("is the head's at the line pressed; in the base's window, and for a file the head lacks, the base's", function()
    eq(url("blob/" .. HEAD .. "/new.lua#L2"), of_pane(COMMITS, { line = 2 }))
    for _, span in ipairs({ COMMITS, WORKTREE }) do
      eq(url("blob/" .. BASE .. "/old.lua#L3"), of_pane(span, { line = 1, base_line = 3 }))
      eq(url("blob/" .. BASE .. "/old.lua"), of_pane(span, { line = 1 }, vim.tbl_extend("force", FILE, { deleted = true })))
    end
  end)

  it("in a real file that moved on, is at the line of the version the cursor's is", function()
    eq(url("blob/" .. HEAD .. "/new.lua#L2"), of_pane(COMMITS, { kind = "worktree", line = 3, now = { "mine", "a", "b", "c" } }))
  end)

  it("in a working tree's file asks for the page at the last commit, with the lines as they are now", function()
    local now = { "mine", "a" }
    eq({ kind = "committed", path = "new.lua", lines = now, line = 2 }, of_pane(WORKTREE, { kind = "worktree", line = 2, now = now }))
    eq({ kind = "committed", path = "new.lua", lines = FILE.lines, line = 2 }, of_pane(WORKTREE, { kind = "worktree", line = 2 }))
  end)
end)

describe("review_pages.of_panel", function()
  local THREAD = { id = "t", comments = { { url = URL .. "pull/7#discussion_r1" } } }
  local FILES = { { path = "a.lua", status = "M" }, { path = "gone.lua", status = "D" } }

  local function of_panel(action, over)
    local panel = { target = PR, files = FILES, span = COMMITS, contents = {}, threads = { THREAD } }
    return review_pages.of_panel(R, vim.tbl_extend("force", panel, over or {}), action)
  end

  it("is what the line stands for", function()
    eq(url("commit/" .. BASE), of_panel({ kind = "commit", sha = BASE }))
    eq(url("blob/" .. HEAD .. "/a.lua"), of_panel({ kind = "file", path = "a.lua" }))
    eq(url("blob/" .. HEAD .. "/a.lua#L4"), of_panel({ kind = "hunk", path = "a.lua", line = 4 }))
    eq(url("blob/" .. BASE .. "/gone.lua"), of_panel({ kind = "file", path = "gone.lua" }))
    eq(url("pull/7#discussion_r1"), of_panel({ kind = "thread", id = "t" }))
    for _, kind in ipairs({ "target", "description", "toggle", "interdiff", "generated" }) do
      eq(url("pull/7"), of_panel({ kind = kind }), kind)
    end
  end)

  it("is none for a draft, a line with nothing behind it, a thread that is gone and one with a foreign link", function()
    local foreign = { id = "f", comments = { { url = "https://evil.example/o/r/pull/7#x" } } }
    eq(nil, of_panel({ kind = "draft", id = "d" }))
    eq(nil, of_panel(nil))
    eq(nil, of_panel({ kind = "thread", id = "gone" }))
    eq(nil, of_panel({ kind = "thread", id = "f" }, { threads = { foreign } }))
  end)

  it("is none for a file of a panel whose files could not be read", function()
    local panel = { target = PR, files = {}, contents = {}, threads = {} }
    eq(nil, review_pages.of_panel(R, panel, { kind = "file", path = "a.lua" }))
  end)

  it("asks for a working tree's file at the last commit, from its first line", function()
    local over = { target = BRANCH, span = WORKTREE, contents = { ["a.lua"] = { "x" } } }
    eq({ kind = "committed", path = "a.lua", lines = { "x" }, line = 1 }, of_panel({ kind = "file", path = "a.lua" }, over))
    eq({ kind = "committed", path = "a.lua", lines = { "x" }, line = 6 }, of_panel({ kind = "hunk", path = "a.lua", line = 6 }, over))
  end)
end)

describe("review_pages.at_tip", function()
  it("reads the file at its path there, but one no commit has and one with no lines", function()
    local function at_tip(changed)
      return review_pages.at_tip(R, TIP, "new.lua", changed)
    end
    eq({ kind = "read", path = "new.lua" }, at_tip(nil))
    eq({ kind = "read", path = "new.lua" }, at_tip({ status = "M" }))
    eq({ kind = "read", path = "old.lua" }, at_tip({ status = "R", old_path = "old.lua" }))
    eq({ kind = "in_no_commit" }, at_tip({ status = "A" }))
    eq(url("blob/" .. TIP .. "/old.lua"), at_tip({ status = "R", old_path = "old.lua", binary = true }))
  end)

  it("property: the page names a line the commit's file has, and the same line when nothing changed", function()
    property(function(rand)
      local committed = gen.random_lines(rand, { min = 1, max = 15 })
      return { committed = committed, mine = gen.random_edit(rand, committed, { non_empty = true }), pick = rand(1, 1000) }
    end, function(case)
      local function named(lines)
        local line = (case.pick - 1) % #lines + 1
        local page = review_pages.at_tip_line(R, TIP, "a.lua", case.committed, { lines = lines, line = line })
        return tonumber(page:match("^" .. vim.pesc(URL .. "blob/" .. TIP .. "/a.lua#L") .. "(%d+)$")), line
      end
      local at = named(case.mine)
      truthy(at and 1 <= at and at <= #case.committed, "line " .. tostring(at))
      local same, asked = named(case.committed)
      eq(asked, same)
    end)
  end)
end)
