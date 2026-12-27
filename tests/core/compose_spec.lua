-- core/compose: what a comment key asks for before a draft or note is found for it: where a target's
-- comments go, the requests refused there, and a request made in a buffer that differs from the file its
-- lines are counted in (FR-039, FR-058, FR-107). Pure over plain tables.

local HEAD, SHA = ("a"):rep(40), ("b"):rep(40)
local PATH = "src/auth.lua"
local FILE = { "one", "two", "three", "four", "five" }
local WORKTREE = { kind = "note", rev = { kind = "worktree" } }
local COMMIT = { kind = "note", rev = { kind = "commit", sha = SHA } }
local PR = { kind = "draft", pr = { number = 142, head_oid = HEAD } }

local function compose()
  return require("lookout.core.compose")
end

local function on_lines(first, last, side, kind)
  return { kind = kind or "comment", path = PATH, side = side or "RIGHT", range = { first = first, last = last } }
end

describe("origin", function()
  it("a PR's comments are drafts at its pushed head, in every state of the PR", function()
    for _, kind in ipairs({ "open_pr", "merged_pr", "closed_pr" }) do
      eq(PR, compose().origin({ kind = kind, pr = PR.pr }), kind)
    end
  end)

  it("the others' are local notes: on the commit reviewed, a catch-up's last, or the working tree", function()
    eq(COMMIT, compose().origin({ kind = "commit", sha = SHA }))
    eq(COMMIT, compose().origin({ kind = "since_last_look", from = HEAD, to = SHA }))
    eq(WORKTREE, compose().origin({ kind = "branch", branch = "topic" }))
  end)

  it("raises for a target kind outside the closed set", function()
    local ok, e = pcall(compose().origin, { kind = "tag" })
    eq(false, ok)
    truthy(tostring(e):find("closed set", 1, true), tostring(e))
  end)
end)

describe("refusal", function()
  it("only a comment on the base's side of a branch review is refused", function()
    for _, c in ipairs({
      { WORKTREE, on_lines(2, 2, "LEFT"), true },
      { WORKTREE, on_lines(2, 2, "RIGHT"), false },
      { WORKTREE, { kind = "file", path = PATH, side = "LEFT" }, false },
      { COMMIT, on_lines(2, 2, "LEFT"), false },
      { PR, on_lines(2, 2, "LEFT"), false },
    }) do
      eq(c[3], compose().refusal(c[1], c[2]) ~= nil, vim.inspect(c))
    end
  end)
end)

describe("on_file", function()
  it("a request made in the file itself is taken as it is when the file has its lines", function()
    for _, shown in ipairs({ false, vim.deepcopy(FILE) }) do
      local req = on_lines(2, 5)
      truthy(rawequal(req, compose().on_file(req, shown or nil, FILE)))
      eq(nil, compose().on_file(on_lines(5, 6), shown or nil, FILE))
      eq(nil, compose().on_file(on_lines(0, 1), shown or nil, FILE))
    end
  end)

  it("a request made in a buffer that differs is put on the file's lines", function()
    local shown = vim.list_extend({ "added", "added too" }, FILE)
    eq(on_lines(2, 3, "LEFT", "suggestion"), compose().on_file(on_lines(4, 5, "LEFT", "suggestion"), shown, FILE))
    eq(on_lines(4, 4), compose().on_file(on_lines(3, 3), { "one", "three", "four", "five" }, FILE))
  end)

  it("lines the file lacks or has changed anchor nowhere, nor do lines the buffer lacks", function()
    local shown = { "one", "two, edited", "three", "four", "five" }
    eq(nil, compose().on_file(on_lines(2, 2), shown, FILE))
    eq(nil, compose().on_file(on_lines(1, 3), shown, FILE))
    eq(nil, compose().on_file(on_lines(5, 6), shown, FILE))
  end)

  it("a line shown sanitized is the same line", function()
    local req = on_lines(2, 2)
    local file = { "one", "two\27[31m", "three" }
    truthy(rawequal(req, compose().on_file(req, vim.tbl_map(require("lookout.core.text").sanitize, file), file)))
  end)

  it("a request on the whole file needs no lines", function()
    local req = { kind = "file", path = PATH, side = "RIGHT" }
    truthy(rawequal(req, compose().on_file(req, { "x" }, {})))
  end)
end)

describe("unanchored", function()
  it("names the lines, the path and what lacks them", function()
    for origin, where in pairs({ [PR] = "the PR's pushed head aaaaaaa", [COMMIT] = "commit bbbbbbb", [WORKTREE] = "the working tree" }) do
      eq(("lookout: lines 2-3 of %s are not in %s, so a comment cannot be anchored there"):format(PATH, where), compose().unanchored(origin, on_lines(2, 3)))
    end
    truthy(compose().unanchored(PR, on_lines(2, 2)):find("lines 2 of", 1, true))
  end)
end)
