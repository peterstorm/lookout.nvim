-- core/history: blame-to-PR and catch-up arithmetic (US9, US11; FR-060 to FR-062). Pure: git's blame
-- porcelain and fugitive's blame lines parsed, the PR that landed a commit chosen, a catch-up's
-- first-parent log grouped by merged PR, recent merges offered as start points, the last-look ref named,
-- and a fugitive blame of another repository than the current directory's refused (foreign_blame).

local history = require("lookout.core.history")

local A = ("a"):rep(40)
local B = ("b"):rep(40)
local C = ("c"):rep(40)
local D = ("d"):rep(40)
local E = ("e"):rep(40)
local ZERO = ("0"):rep(40)

local raises_precondition = require("core.support.contract").raises_precondition

---`git blame --porcelain -L n,n` for one line of a committed file.
local function porcelain(sha, extra)
  local lines = {
    sha .. " 7 7 1",
    "author carol",
    "author-mail <carol@example.com>",
    "author-time 1765418400",
    "author-tz +0000",
    "committer bob",
    "committer-mail <bob@example.com>",
    "committer-time 1765418400",
    "committer-tz +0000",
    "summary Add login form",
  }
  vim.list_extend(lines, extra or {})
  vim.list_extend(lines, { "filename src/user.lua", "\tlocal login = form()" })
  return lines
end

local function merged(number, base_ref, at)
  return {
    number = number,
    title = "PR " .. number,
    author = { kind = "user", login = "carol" },
    base_ref = base_ref,
    state = { kind = "merged", at = at },
  }
end

local function with_state(number, base_ref, state)
  local pr = merged(number, base_ref, 0)
  pr.state = state
  return pr
end

local function commit(sha, parents, subject, at)
  return { sha = sha, parents = parents, subject = subject, author = "dave", at = at or 0 }
end

local function file(path)
  return { path = path, status = "M", old_path = nil, blob = A, additions = 1, deletions = 1, generated = false, threads = 0 }
end

describe("parse_blame", function()
  it("reads a committed line's commit, subject and git author", function()
    eq({ kind = "commit", commit = A, summary = "Add login form", git_author = "carol" }, history.parse_blame(porcelain(A)))
  end)

  it("answers the commit lowercase, SHA-1 or SHA-256", function()
    eq(A, history.parse_blame(porcelain(A:upper())).commit)
    local sha256 = ("f"):rep(64)
    eq(sha256, history.parse_blame(porcelain(sha256)).commit)
  end)

  it("reads past previous and boundary lines, and keeps a subject's inner spaces", function()
    local lines = porcelain(A, { "previous " .. B .. " src/user.lua", "boundary" })
    lines[10] = "summary Merge pull request #120 from lookout/login"
    eq({
      kind = "commit",
      commit = A,
      summary = "Merge pull request #120 from lookout/login",
      git_author = "carol",
    }, history.parse_blame(lines))
  end)

  it("a line no commit has yet (unsaved, uncommitted, or from --contents) is uncommitted", function()
    local not_committed = porcelain(ZERO)
    not_committed[2], not_committed[10] = "author Not Committed Yet", "summary Version of src/user.lua from src/user.lua"
    eq({ kind = "uncommitted" }, history.parse_blame(not_committed))
    local external = porcelain(ZERO)
    external[2] = "author External file (--contents)"
    eq({ kind = "uncommitted" }, history.parse_blame(external))
    eq({ kind = "uncommitted" }, history.parse_blame({ ZERO .. " 3 3 1" }), "headers do not matter for no commit")
  end)

  it("answers nil for what is not one line's blame porcelain", function()
    eq(nil, history.parse_blame({}), "nothing")
    eq(nil, history.parse_blame({ "fatal: no such path src/user.lua in HEAD" }), "an error message")
    eq(nil, history.parse_blame(porcelain(A:sub(1, 12))), "an abbreviated commit")
    eq(nil, history.parse_blame(porcelain(A:sub(1, 39) .. "g")), "not hex")
    local no_numbers = porcelain(A)
    no_numbers[1] = A
    eq(nil, history.parse_blame(no_numbers), "a header without line numbers")
    local no_summary = vim.tbl_filter(function(l)
      return not vim.startswith(l, "summary ")
    end, porcelain(A))
    eq(nil, history.parse_blame(no_summary), "a commit without its summary")
    local no_author = vim.tbl_filter(function(l)
      return not vim.startswith(l, "author ")
    end, porcelain(A))
    eq(nil, history.parse_blame(no_author), "a commit without its author")
  end)

  it("never raises, and answers only nil or a well-formed BlameLine", function()
    local pieces = { A, ZERO, "7 7 1", "author x", "summary y", "\tcode", "", " ", "summary", "author", "%", "\0" }
    property(function(rand)
      local lines = {}
      for i = 1, rand(0, 6) do
        local parts = {}
        for j = 1, rand(1, 3) do
          parts[j] = pieces[rand(1, #pieces)]
        end
        lines[i] = table.concat(parts, rand(1, 2) == 1 and " " or "")
      end
      return lines
    end, function(lines)
      local ok, got = pcall(history.parse_blame, lines)
      truthy(ok, "raised: " .. tostring(got))
      if got ~= nil then
        truthy(got.kind == "commit" or got.kind == "uncommitted", vim.inspect(got))
        if got.kind == "commit" then
          truthy(got.commit:find("^%x+$") and (#got.commit == 40 or #got.commit == 64), vim.inspect(got))
          eq("string", type(got.summary))
          eq("string", type(got.git_author))
        end
      end
    end)
  end)
end)

describe("parse_fugitive_blame_line", function()
  ---What a line naming the commit `rev` answers.
  local function commit(rev)
    return { ok = true, value = { kind = "commit", rev = rev } }
  end

  it("answers the abbreviated commit a fugitiveblame line starts with", function()
    eq(commit("1a2b3c4d"), history.parse_fugitive_blame_line("1a2b3c4d (carol 2025-12-11 10:00:00 +0000  3) "))
    eq(commit("1a2b3c4d"), history.parse_fugitive_blame_line("1a2b3c4d src/user.lua (carol 2025-12-11 10:00:00 +0000 3) "))
    eq(commit("1a2b3c4"), history.parse_fugitive_blame_line("1a2b3c4 12 (carol 2025-12-11 10:00:00 +0000 3) "))
  end)

  it("reads past fugitive's boundary and score markers, and answers lowercase", function()
    eq(commit("1a2b3c4"), history.parse_fugitive_blame_line("^1a2b3c4 (carol 2025-12-11 10:00:00 +0000 3) "))
    eq(commit("1a2b3c4"), history.parse_fugitive_blame_line("*?1a2b3c4 (carol 2025-12-11 10:00:00 +0000 3) "))
    eq(commit("1a2b3c4"), history.parse_fugitive_blame_line("1A2B3C4 (carol 2025-12-11 10:00:00 +0000 3) "))
  end)

  it("answers uncommitted for git's zero id alone", function()
    local uncommitted = { ok = true, value = { kind = "uncommitted" } }
    eq(uncommitted, history.parse_fugitive_blame_line("00000000 (Not Committed Yet 2025-12-11 10:00:00 +0000 3) "))
    eq(uncommitted, history.parse_fugitive_blame_line(ZERO .. " (Not Committed Yet 2025-12-11 10:00:00 +0000 3) "))
  end)

  it("a boundary commit's blank id (`:Git blame -b`) and any line it cannot read are a failed blame naming the line", function()
    for _, line in ipairs({
      "         (carol 2025-12-11 10:00:00 +0000 3) ",
      "",
      "local x = 1",
      "abc (too short to be a commit)",
      "000 (too short to be the zero id)",
      " 1a2b3c4 (indented)",
      "1a2b3c4g (not hex to its end)",
    }) do
      eq({
        ok = false,
        error = { kind = "local_failed", op = "blame", detail = ('fugitive\'s blame names no commit on the line "%s"'):format(line) },
      }, history.parse_fugitive_blame_line(line))
    end
  end)
end)

describe("join_prs", function()
  it("FR-104: joins a commit's stored PRs with a newer answer by number, the newer one's version winning", function()
    local open = with_state(7, "main", { kind = "open" })
    local backport = merged(125, "release/1.x", 100)
    local landed = merged(7, "main", 300)
    local other = with_state(9, "main", { kind = "open" })
    eq({ landed, backport, other }, history.join_prs({ open, backport }, { other, landed }))
  end)

  it("keeps the stored list for an empty answer, and is the answer when nothing is stored", function()
    local pr = merged(7, "main", 300)
    eq({ pr }, history.join_prs({ pr }, {}))
    eq({ pr }, history.join_prs({}, { pr }))
  end)

  it("property: holds every number once, the newer version of each; joining the same answer again changes nothing; its inputs stay", function()
    local function gen(rand, state)
      local prs, seen = {}, {}
      for _ = 1, rand(0, 5) do
        local n = rand(1, 6)
        if not seen[n] then
          seen[n] = true
          prs[#prs + 1] = with_state(n, "main", state)
        end
      end
      return prs
    end
    local function by_number(prs)
      local out = {}
      for _, pr in ipairs(prs) do
        eq(nil, out[pr.number], "each number once")
        out[pr.number] = pr
      end
      return out
    end
    property(function(rand)
      return { stored = gen(rand, { kind = "open" }), newer = gen(rand, { kind = "merged", at = 5 }) }
    end, function(c)
      local before = vim.deepcopy(c)
      local joined = history.join_prs(c.stored, c.newer)
      eq(vim.tbl_extend("force", by_number(c.stored), by_number(c.newer)), by_number(joined))
      eq(joined, history.join_prs(joined, c.newer))
      eq(before, c)
    end)
  end)
end)

describe("choose_pr", function()
  it("chooses the PR merged into the default branch over a backport into another branch", function()
    local backport, landed = merged(125, "release/1.x", 100), merged(120, "main", 200)
    eq(landed, history.choose_pr({ backport, landed }, "main"))
    eq(backport, history.choose_pr({ backport, landed }, "release/1.x"))
  end)

  it("ignores open and closed PRs, and answers nil when none merged into the branch", function()
    local open = with_state(7, "main", { kind = "open" })
    local closed = with_state(8, "main", { kind = "closed" })
    eq(nil, history.choose_pr({ open, closed, merged(9, "develop", 1) }, "main"))
    eq(nil, history.choose_pr({}, "main"))
  end)

  it("the earliest merge wins, then the lowest number", function()
    local late, early, early_high = merged(3, "main", 300), merged(5, "main", 100), merged(9, "main", 100)
    eq(early, history.choose_pr({ late, early_high, early }, "main"))
  end)

  it("answers the same PR in any order, one that merged into the branch, merged no later than any other", function()
    local bases = { "main", "release/1.x" }
    property(function(rand)
      local prs = {}
      for i = 1, rand(0, 6) do
        local state = ({ { kind = "open" }, { kind = "closed" }, { kind = "merged", at = rand(1, 4) } })[rand(1, 3)]
        prs[i] = with_state(i, bases[rand(1, 2)], state)
      end
      local shuffled = vim.deepcopy(prs)
      for i = #shuffled, 2, -1 do
        local j = rand(1, i)
        shuffled[i], shuffled[j] = shuffled[j], shuffled[i]
      end
      return { prs = prs, shuffled = shuffled }
    end, function(c)
      local got = history.choose_pr(c.prs, "main")
      eq(got, history.choose_pr(c.shuffled, "main"), "order-independent")
      local candidates = vim.tbl_filter(function(pr)
        return pr.base_ref == "main" and pr.state.kind == "merged"
      end, c.prs)
      eq(#candidates == 0, got == nil, "nil iff no PR merged into main")
      if got then
        eq("main", got.base_ref)
        eq("merged", got.state.kind)
        for _, pr in ipairs(candidates) do
          truthy(got.state.at < pr.state.at or (got.state.at == pr.state.at and got.number <= pr.number), vim.inspect(pr))
        end
      end
    end)
  end)
end)

describe("group", function()
  it("groups a catch-up's first-parent log by merged PR, oldest first, a direct push as its own group", function()
    local pr120, pr121 = merged(120, "main", 100), merged(121, "main", 200)
    local commits = {
      commit(D, { C }, "Trim the old module"),
      commit(C, { B, E }, "Merge pull request #121 from lookout/util"),
      commit(B, { A, E }, "Merge pull request #120 from lookout/login"),
    }
    local groups = history.group(commits, {
      [B] = { merged(125, "release/1.x", 50), pr120 },
      [C] = { pr121 },
      [D] = {},
    }, {
      [B] = { file("src/user.lua") },
      [C] = { file("src/util.lua") },
      [D] = { file("src/old.lua") },
    }, "main")
    eq({
      { kind = "pr", pr = pr120, commit = B, files = { file("src/user.lua") } },
      { kind = "pr", pr = pr121, commit = C, files = { file("src/util.lua") } },
      { kind = "direct", commit = D, subject = "Trim the old module", files = { file("src/old.lua") } },
    }, groups)
  end)

  it("a commit GitHub ties only to a PR into another branch, or to an unmerged PR, is a direct push", function()
    local commits = { commit(B, { A }, "Fix release"), commit(A, { E }, "Start login") }
    eq({
      { kind = "direct", commit = A, subject = "Start login", files = {} },
      { kind = "direct", commit = B, subject = "Fix release", files = {} },
    }, history.group(commits, {
      [A] = { with_state(4, "main", { kind = "open" }) },
      [B] = { merged(3, "release/1.x", 1) },
    }, { [A] = {}, [B] = {} }, "main"))
  end)

  it("lists each group's files in path order and leaves its inputs alone", function()
    local files = { file("src/z.lua"), file("a.lua"), file("src/b.lua") }
    local commits = { commit(A, { E }, "Touch files") }
    local before = vim.deepcopy({ commits, files })
    local groups = history.group(commits, { [A] = {} }, { [A] = files }, "main")
    eq({ "a.lua", "src/b.lua", "src/z.lua" }, vim.tbl_map(function(f)
      return f.path
    end, groups[1].files))
    eq(before, { commits, files })
  end)

  it("an empty range has no groups", function()
    eq({}, history.group({}, {}, {}, "main"))
  end)

  it("raises for a commit whose PRs or files the caller did not read", function()
    local commits = { commit(A, { E }, "x") }
    raises_precondition("group", history.group, commits, {}, { [A] = {} }, "main")
    raises_precondition("group", history.group, commits, { [A] = {} }, {}, "main")
  end)
end)

describe("recent_merges", function()
  it("offers the log's merge commits, newest first, each starting at its first parent", function()
    local log = {
      commit(D, { C }, "Trim the old module", 400),
      commit(C, { B, E }, "Merge pull request #121 from lookout/util", 300),
      commit(B, { A, E }, "Merge pull request #120 from lookout/login", 200),
      commit(A, { E }, "base", 100),
    }
    eq({
      { merge = C, from = B, subject = "Merge pull request #121 from lookout/util", at = 300 },
      { merge = B, from = A, subject = "Merge pull request #120 from lookout/login", at = 200 },
    }, history.recent_merges(log, 10))
    eq({ { merge = C, from = B, subject = "Merge pull request #121 from lookout/util", at = 300 } }, history.recent_merges(log, 1))
    eq({}, history.recent_merges(log, 0))
    eq({}, history.recent_merges({ commit(A, { E }, "no merge") }, 5))
  end)

  it("raises for a limit that is not a count", function()
    raises_precondition("recent_merges", history.recent_merges, {}, -1)
    raises_precondition("recent_merges", history.recent_merges, {}, 1.5)
  end)
end)

describe("last_look_ref", function()
  it("names the branch's last-look ref under refs/lookout/", function()
    local path = require("lookout.core.path")
    eq("refs/lookout/last-look/main", history.last_look_ref("main"))
    eq("refs/lookout/last-look/feature/login", history.last_look_ref("feature/login"))
    truthy(path.ref_name(history.last_look_ref("feature/login")).ok, "a ref lookout may write")
  end)

  it("raises for no branch", function()
    raises_precondition("last_look_ref", history.last_look_ref, "")
    raises_precondition("last_look_ref", history.last_look_ref, nil)
  end)
end)

describe("foreign_blame", function()
  local COMMON = "/home/carol/lookout/.git"

  ---v1's refusal of a blame of another repository, naming the directory fugitive named.
  local function foreign(raw)
    return {
      kind = "local_failed",
      op = "blame",
      detail = ("this blame is of %s, not of the current directory's repository %s"):format(raw, COMMON),
    }
  end

  it("refuses a blame whose repository fugitive cannot name, naming the current directory's", function()
    eq({
      kind = "local_failed",
      op = "blame",
      detail = "fugitive cannot say which repository this blame is of; it is not answered from the current directory's repository "
        .. COMMON,
    }, history.foreign_blame(nil, COMMON))
  end)

  it("refuses a blame of another repository, naming both", function()
    local other = "/home/carol/other/.git"
    eq(foreign(other), history.foreign_blame({ raw = other, real = other }, COMMON))
  end)

  it("answers nil for a blame of the current directory's repository", function()
    eq(nil, history.foreign_blame({ raw = COMMON, real = COMMON }, COMMON))
  end)

  it("answers nil for a blame in one of its linked worktrees, whose git dir lies inside the common dir", function()
    local linked = COMMON .. "/worktrees/login"
    eq(nil, history.foreign_blame({ raw = linked, real = linked }, COMMON))
  end)

  it("refuses a submodule's blame: its git dir lies inside the common dir, or a linked worktree's, but is another repository", function()
    for _, sub in ipairs({ COMMON .. "/modules/vendor", COMMON .. "/worktrees/login/modules/vendor", COMMON .. "/worktrees" }) do
      eq(foreign(sub), history.foreign_blame({ raw = sub, real = sub }, COMMON))
    end
  end)

  it("refuses a directory that only shares the common dir's name as a prefix", function()
    local sibling = COMMON .. "-backup"
    eq(foreign(sibling), history.foreign_blame({ raw = sibling, real = sibling }, COMMON))
  end)

  it("compares by the real path: a symlinked dir whose real path is the common dir is answered", function()
    eq(nil, history.foreign_blame({ raw = "/tmp/link-to-lookout/.git", real = COMMON }, COMMON))
    eq(nil, history.foreign_blame({ raw = "/tmp/link/worktrees/login", real = COMMON .. "/worktrees/login" }, COMMON))
  end)

  it("a symlinked dir whose real path lies outside the common dir is refused, the text naming the raw dir as v1", function()
    local raw = COMMON .. "/worktrees/escape" -- a symlink inside the common dir, pointing out of it
    eq(foreign(raw), history.foreign_blame({ raw = raw, real = "/srv/elsewhere/.git" }, COMMON))
  end)

  it("answers nil exactly when the real path is the common dir or one of its worktrees/, and its refusal names raw, never real", function()
    local parts = { "home", "carol", "lookout", ".git", "worktrees", "x", ".git-x", "link" }
    property(function(rand)
      local function dir()
        local segs = {}
        for i = 1, rand(1, 6) do
          segs[i] = parts[rand(1, #parts)]
        end
        return "/" .. table.concat(segs, "/")
      end
      -- the common dir, inside it, a sibling sharing its name as a prefix, or elsewhere
      local linked = COMMON .. "/worktrees/" .. parts[rand(1, #parts)]
      local real = ({ COMMON, COMMON .. dir(), COMMON .. "-x" .. dir(), "/real" .. dir(), linked, linked .. dir() })[rand(1, 6)]
      return { raw = "/raw" .. dir(), real = real }
    end, function(d)
      local got = history.foreign_blame(d, COMMON)
      local segments = vim.split(d.real, "/", { plain = true })
      local ours = d.real == COMMON
        or vim.startswith(d.real, COMMON .. "/worktrees/") and #segments == #vim.split(COMMON, "/", { plain = true }) + 2
      eq(ours, got == nil, "nil iff the real path is the common dir or a linked worktree's")
      if got then
        eq(foreign(d.raw), got)
        if vim.startswith(d.real, "/real/") then -- a path neither raw nor the common dir holds
          eq(nil, got.detail:find(d.real, 1, true), "the refusal never names the real path")
        end
      end
    end)
  end)
end)
