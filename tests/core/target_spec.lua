-- core/target: `:Review`'s arguments, the default target, the PR targets and the pick list (FR-010,
-- FR-020 to FR-024; AD-8, AD-25, AD-27). Pure. Types: lua/lookout/types/target.lua (CT-4).
--   parse           `:Review <args>` -> ReviewCommand: the trust boundary for these arguments
--   choose_default  the branch's open PR, else a catch-up on the default branch, else a branch review
--   of_detail       PrDetail -> the PR variant its state names; the only constructor of PR targets
--   pick_list       review requested, then mine, then the rest, each most recently updated first
--   hidden_line     `showing <shown> of <total_open> open PRs`, only when PRs are hidden
--   is_pr           whether a target reviews a PR, by its kind
--   side_commits    the commit each side of a target shows: both, a root commit's head, a branch's base
--   diff_key        what a target's diff is kept under, nil without a commit on both sides

local function target()
  return require("lookout.core.target")
end

local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local GHE = { host = "ghe.corp.example", owner = "team", name = "svc" }
local SHA1 = "0123456789abcdef0123456789abcdef01234567"
local SHA2 = ("ab"):rep(20)
local SHA256 = ("cd"):rep(32)
local PR_MAX = 2147483647

local USAGE_FORMS = { "<number>", "#<number>", "<PR URL>", "<commit SHA>", "since [<rev>]", "pick", "worktree", "refresh", "close", "done" }

local function parse(args, repo)
  return target().parse(args, repo or REPO)
end

local function open(request)
  return { kind = "open", request = request }
end

local function pr(n)
  return open({ kind = "pr", number = n })
end

local function short(rev)
  return { kind = "short", rev = rev }
end

local function full(sha)
  return { kind = "full", sha = sha }
end

---Asserts `args` parses to invalid, its text the arguments as typed.
local function invalid(args, repo)
  local got = parse(args, repo)
  eq("invalid", got.kind, ("%q: %s"):format(args, vim.inspect(got)))
  eq(args, got.text, "invalid's text is the arguments as typed")
  return got
end

-- parse ----------------------------------------------------------------------------------------------------

describe("target.parse", function()
  it("no argument (or only blanks) asks for the default target", function()
    for _, args in ipairs({ "", " ", "\t  " }) do
      eq(open({ kind = "default" }), parse(args), vim.inspect(args))
    end
  end)

  it("a bare number of 1 to 6 digits, or #<number> up to GitHub's Int, is a PR, blanks around it ignored", function()
    local cases = {
      ["142"] = pr(142),
      ["#142"] = pr(142),
      ["1"] = pr(1),
      ["#1"] = pr(1),
      ["999999"] = pr(999999),
      ["  142  "] = pr(142),
      ["#1234567"] = pr(1234567),
      ["#" .. PR_MAX] = pr(PR_MAX),
    }
    for args, want in pairs(cases) do
      eq(want, parse(args), args)
    end
  end)

  it("a number that is no PR number is invalid: zero, a leading zero, beyond GitHub's Int, or not decimal", function()
    for _, args in ipairs({ "0", "#0", "042", "#042", "#" .. (PR_MAX + 1), "#", "#12a", "# 12", "-1", "+5", "1.5", "##1" }) do
      invalid(args)
    end
  end)

  it("7 or more hex characters are a commit: 40 or 64 are a full id (lowercased), any other length a short revision", function()
    eq(open({ kind = "commit", rev = short("1234567") }), parse("1234567"), "7 digits are hex, not a PR")
    eq(open({ kind = "commit", rev = short("abc1234") }), parse("abc1234"))
    eq(open({ kind = "commit", rev = short("0badc0de1") }), parse("0badc0de1"))
    eq(open({ kind = "commit", rev = short("ABCDEF0") }), parse("ABCDEF0"))
    eq(open({ kind = "commit", rev = full(SHA1) }), parse(SHA1))
    eq(open({ kind = "commit", rev = full(SHA1) }), parse(SHA1:upper()))
    eq(open({ kind = "commit", rev = full(SHA256) }), parse(SHA256))
  end)

  it("fewer than 7 hex characters that are not a number, and non-hex words, are invalid", function()
    for _, args in ipairs({ "abcdef", "abc12", "frobnicate", "main", "HEAD", "abc123g", "HEAD~1" }) do
      invalid(args)
    end
  end)

  it("a PR URL of the given repository is that PR: http or https, any case of owner and name, a trailing page, query or fragment", function()
    local cases = {
      "https://github.com/lookout/demo/pull/142",
      "https://github.com/lookout/demo/pull/142/",
      "https://github.com/lookout/demo/pull/142/files",
      "https://github.com/lookout/demo/pull/142/commits/" .. SHA1,
      "https://github.com/lookout/demo/pull/142#discussion_r1",
      "https://github.com/lookout/demo/pull/142?w=1",
      "http://github.com/lookout/demo/pull/142",
      "https://GitHub.com/Lookout/Demo/pull/142",
      "https://www.github.com/lookout/demo/pull/142",
      "  https://github.com/lookout/demo/pull/142  ",
    }
    for _, url in ipairs(cases) do
      eq(pr(142), parse(url), url)
    end
    eq(pr(7), parse("https://ghe.corp.example/team/svc/pull/7", GHE), "a GitHub Enterprise repository")
  end)

  it("with no repository chosen a PR URL of any repository is that PR, and every other argument reads as before", function()
    local function unchosen(args)
      return target().parse(args)
    end
    eq(pr(142), unchosen("https://github.com/someone/else/pull/142/files"))
    eq(pr(7), unchosen("https://ghe.corp.example/team/svc/pull/7"))
    for _, args in ipairs({ "https://github.com/lookout/demo/issues/142", "https://github.com/lookout/demo/pull/0", "frobnicate" }) do
      eq("invalid", unchosen(args).kind, args)
    end
    for _, args in ipairs({ "", "142", "#142", "abc1234", "since main", "pick", "close" }) do
      eq(parse(args), unchosen(args), args)
    end
  end)

  it("a URL of another repository or host, or not of a PR, is invalid", function()
    for _, url in ipairs({
      "https://github.com/someone/else/pull/142",
      "https://github.com/lookout/demo2/pull/142",
      "https://github.com/lookout/demo.git/pull/142",
      "https://gitlab.com/lookout/demo/pull/142",
      "https://ghe.corp.example/lookout/demo/pull/142",
      "https://github.com/lookout/demo/issues/142",
      "https://github.com/lookout/demo/pull/",
      "https://github.com/lookout/demo/pull/0",
      "https://github.com/lookout/demo/pull/14a",
      "https://github.com/lookout/demo/pull/142x",
      "https://github.com/lookout/demo/pulls/142",
      "https://github.com/lookout/demo",
      "ssh://git@github.com/lookout/demo/pull/142",
      "github.com/lookout/demo/pull/142",
    }) do
      invalid(url)
    end
    invalid("https://github.com/lookout/demo/pull/142", GHE)
  end)

  it("since alone is the catch-up from the stored last-look point; since <rev> from that revision", function()
    eq(open({ kind = "since" }), parse("since"))
    eq(nil, parse("since").request.rev, "no revision")
    eq(open({ kind = "since", rev = short("main") }), parse("since main"))
    eq(open({ kind = "since", rev = short("v1.2.0") }), parse("since  v1.2.0"))
    eq(open({ kind = "since", rev = short("origin/main") }), parse("since origin/main"))
    eq(open({ kind = "since", rev = short("abc1234") }), parse("since abc1234"))
    eq(open({ kind = "since", rev = full(SHA2) }), parse("since " .. SHA2:upper()))
  end)

  it("since with an option-like, ranged, unsafe or second revision is invalid", function()
    for _, args in ipairs({
      "since --upload-pack=touch",
      "since -n",
      "since a..b",
      "since main~1",
      "since main^",
      "since a b",
      "since $(touch x)",
      "since main;ls",
    }) do
      invalid(args)
    end
  end)

  it("a revision core/path refuses is invalid, as a commit as for since: never a request without its revision", function()
    local patch = require("support.patch")
    local result = require("lookout.core.result")
    local refuse = function()
      return result.err({ kind = "local_failed", op = "path.rev_arg", detail = "refused" })
    end
    patch.with_patched(patch.field(require("lookout.core.path"), "rev_arg", refuse), function()
      invalid("abc1234")
      invalid(SHA1)
      invalid("since abc1234")
    end)
  end)

  it("pick, worktree, refresh, close and done are commands, alone and as written", function()
    for _, word in ipairs({ "pick", "worktree", "refresh", "close", "done" }) do
      eq({ kind = word }, parse(word), word)
      eq({ kind = word }, parse(" " .. word .. " "), word)
      invalid(word:upper())
      invalid(word .. " 142")
      invalid("142 " .. word)
    end
  end)

  it("more than one argument, or anything else, is invalid", function()
    for _, args in ipairs({ "142 143", "#142 #143", "open 142", "default", "since since x", "pick pick", "\27[31m142" }) do
      invalid(args)
    end
  end)

  it("invalid's usage is one line naming every accepted form, the same for every invalid argument", function()
    local a, b = invalid("frobnicate"), invalid("142 143")
    eq(a.usage, b.usage, "one usage line")
    eq(nil, a.usage:find("[\n\r]"), "one line: " .. a.usage)
    truthy(vim.startswith(a.usage, ":Review"), "names the command: " .. a.usage)
    for _, form in ipairs(USAGE_FORMS) do
      truthy(a.usage:find(form, 1, true) ~= nil, ("the usage names %q: %s"):format(form, a.usage))
    end
  end)

  it("property: every accepted command renders back to text that parses to the same command", function()
    local words = { "pick", "worktree", "refresh", "close", "done" }
    local hexd = "0123456789abcdef"
    local function hex(rand, n)
      local out = {}
      for i = 1, n do
        local k = rand(1, 16)
        out[i] = hexd:sub(k, k)
      end
      return table.concat(out)
    end
    local function rev(rand)
      local pick = rand(1, 3)
      if pick == 1 then
        return full(hex(rand, rand(1, 2) == 1 and 40 or 64))
      elseif pick == 2 then
        return short(hex(rand, rand(7, 39)))
      end
      return short(({ "main", "release/1.x", "v2.0.1", "feature_x", "origin/main" })[rand(1, 5)])
    end
    ---A command and one text that spells it.
    property(300, function(rand)
      local k = rand(1, 7)
      if k == 1 then
        local n = rand(1, 999999)
        return { pr(n), rand(1, 2) == 1 and tostring(n) or ("#" .. n) }
      elseif k == 2 then
        local n = rand(1, PR_MAX)
        return { pr(n), ("https://github.com/lookout/demo/pull/%d"):format(n) }
      elseif k == 3 then
        local r = rev(rand)
        if r.kind == "short" and not r.rev:find("^%x+$") then
          r = short(hex(rand, rand(7, 39)))
        end
        return { open({ kind = "commit", rev = r }), r.sha or r.rev }
      elseif k == 4 then
        local r = rev(rand)
        return { open({ kind = "since", rev = r }), "since " .. (r.sha or r.rev) }
      elseif k == 5 then
        return { open({ kind = "since" }), "since" }
      elseif k == 6 then
        return { open({ kind = "default" }), "" }
      end
      local w = words[rand(1, #words)]
      return { { kind = w }, w }
    end, function(case)
      eq(case[1], parse(case[2]), case[2])
    end)
  end)

  it("property: any text parses without raising to one ReviewCommand kind; nothing accepted reads as an option or leaves the PR range", function()
    local alphabet = "0123456789abcdefABCDEF#/:. -_~^$;\t\n\27xyzsincepkworlfdh"
    local kinds = { open = true, pick = true, worktree = true, refresh = true, close = true, done = true, invalid = true }
    property(500, function(rand)
      local out = {}
      for i = 1, rand(0, 14) do
        local k = rand(1, #alphabet)
        out[i] = alphabet:sub(k, k)
      end
      return table.concat(out)
    end, function(s)
      local ok, got = pcall(parse, s)
      truthy(ok, "parse raised: " .. tostring(got))
      truthy(kinds[got.kind], "kind " .. tostring(got.kind))
      if got.kind == "invalid" then
        eq(s, got.text)
        return
      end
      local req = got.request
      if req and req.kind == "pr" then
        truthy(math.floor(req.number) == req.number and req.number >= 1 and req.number <= PR_MAX, "PR number " .. req.number)
      end
      local r = req and req.rev
      if r then
        local text = r.sha or r.rev
        truthy(text:sub(1, 1) ~= "-", "option-like revision " .. text)
        truthy(text:find("^[A-Za-z0-9._/-]+$") ~= nil and not text:find("..", 1, true), "unsafe revision " .. text)
      end
    end)
  end)
end)

-- choose_default ------------------------------------------------------------------------------------------

local function summary(n, head_ref, updated_at, extra)
  local s = {
    number = n,
    title = "PR " .. n,
    author = { kind = "user", login = "someone" },
    is_draft = false,
    head_ref = head_ref,
    head_oid = SHA2,
    base_ref = "main",
    updated_at = updated_at,
    review_requested = false,
    viewer_is_author = false,
    files = {},
    files_truncated = false,
  }
  for k, v in pairs(extra or {}) do
    s[k] = v
  end
  return s
end

local function on_branch(name)
  return { kind = "branch", name = name, oid = SHA1 }
end

local DETACHED = { kind = "detached", oid = SHA1 }

describe("target.choose_default", function()
  local function choose(head, prs)
    return target().choose_default(head, "main", prs or {})
  end

  it("FR-021: on the head branch of an open PR, that PR", function()
    local prs = { summary(7, "other", 50), summary(142, "feature/auth", 10) }
    eq({ kind = "open_pr", number = 142 }, choose(on_branch("feature/auth"), prs))
  end)

  it("FR-021: when several open PRs have the current branch as head, the most recently updated", function()
    local prs = { summary(1, "topic", 10), summary(2, "topic", 30), summary(3, "topic", 20), summary(4, "else", 99) }
    eq({ kind = "open_pr", number = 2 }, choose(on_branch("topic"), prs))
  end)

  it("FR-021: an open PR of the current branch comes first even on the default branch", function()
    eq({ kind = "open_pr", number = 9 }, choose(on_branch("main"), { summary(9, "main", 1) }))
  end)

  it("FR-021: on the default branch with no PR of its own, the catch-up on it", function()
    eq({ kind = "since_last_look", branch = "main" }, choose(on_branch("main"), { summary(9, "topic", 1) }))
    eq({ kind = "since_last_look", branch = "trunk" }, target().choose_default(on_branch("trunk"), "trunk", {}))
  end)

  it("FR-021: on another branch without a PR, a branch review of it against the default branch", function()
    local head = on_branch("topic")
    eq({ kind = "branch", head = head, base_branch = "main" }, choose(head, { summary(9, "other", 1) }))
  end)

  it("FR-021: a detached HEAD is a branch review, even at a PR's head commit; no branch name stands for it", function()
    local prs = { summary(9, "HEAD", 1, { head_oid = SHA1 }), summary(10, "main", 2) }
    eq({ kind = "branch", head = DETACHED, base_branch = "main" }, choose(DETACHED, prs))
  end)

  it("a PR from another repository whose branch has the current branch's name counts only when HEAD is its head", function()
    local fork = summary(7, "main", 50, { cross_repository = true, head_oid = SHA2 })
    eq({ kind = "since_last_look", branch = "main" }, choose(on_branch("main"), { fork }), "my own main, not the fork's")
    eq({ kind = "open_pr", number = 7 }, choose({ kind = "branch", name = "main", oid = SHA2 }, { fork }), "the fork's head checked out")
    local own = summary(3, "topic", 10)
    local newer_fork = summary(8, "topic", 90, { cross_repository = true })
    eq({ kind = "open_pr", number = 3 }, choose(on_branch("topic"), { newer_fork, own }), "a later fork PR does not hide mine")
  end)

  it("a branch with no commit yet has nothing to review: unborn, naming the branch", function()
    eq({ kind = "unborn", branch = "fresh" }, choose({ kind = "unborn", name = "fresh" }, { summary(1, "fresh", 1) }))
  end)

  it("property: open_pr iff a PR's head is the current branch, and then the most recently updated such PR", function()
    local branches = { "main", "topic", "feature/x", "fix" }
    property(200, function(rand)
      local prs = {}
      for i = 1, rand(0, 6) do
        prs[i] = summary(i, branches[rand(1, #branches)], rand(1, 1000) * 10 + i)
      end
      return { branch = branches[rand(1, #branches)], prs = prs }
    end, function(case)
      local got = choose(on_branch(case.branch), case.prs)
      local newest
      for _, p in ipairs(case.prs) do
        if p.head_ref == case.branch and (newest == nil or p.updated_at > newest.updated_at) then
          newest = p
        end
      end
      if newest then
        eq({ kind = "open_pr", number = newest.number }, got)
      elseif case.branch == "main" then
        eq("since_last_look", got.kind)
      else
        eq("branch", got.kind)
      end
    end)
  end)
end)

-- of_detail -----------------------------------------------------------------------------------------------

local function core(n)
  return {
    number = n,
    title = "Refactor auth",
    body = "body",
    author = { kind = "user", login = "alice" },
    url = "https://github.com/lookout/demo/pull/" .. n,
    is_draft = false,
    base_ref = "main",
    base_oid = SHA1,
    head_ref = "feature/auth",
    head_oid = SHA2,
    viewer_is_author = false,
    checks = "passing",
    updated_at = 1765497600,
  }
end

local BOB = { kind = "user", login = "bob" }
local UNKNOWN = { kind = "unknown" }
local CHECKED_OUT = { kind = "checked_out", owner = "user", root = "/work/demo", local_only = 1, pr_only = 2 }

describe("target.of_detail", function()
  local function of_detail(state, mode)
    return target().of_detail({ core = core(142), state = state }, mode)
  end

  it("FR-020: an open PR is an open_pr target, a snapshot unless a mode is given", function()
    eq({ kind = "open_pr", pr = core(142), mode = { kind = "snapshot" } }, of_detail({ kind = "open" }))
    eq({ kind = "open_pr", pr = core(142), mode = CHECKED_OUT }, of_detail({ kind = "open" }, CHECKED_OUT))
  end)

  it("FR-023: a merged PR is a merged_pr target carrying who merged it and when; a mode is ignored", function()
    local want = { kind = "merged_pr", pr = core(142), merged_by = BOB, merged_at = 1765500000 }
    eq(want, of_detail({ kind = "merged", merged_by = BOB, merged_at = 1765500000 }))
    eq(want, of_detail({ kind = "merged", merged_by = BOB, merged_at = 1765500000 }, CHECKED_OUT))
    eq(UNKNOWN, of_detail({ kind = "merged", merged_by = UNKNOWN, merged_at = 1 }).merged_by, "a null merger")
  end)

  it("FR-023: a PR closed without merging is a closed_pr target carrying who closed it and when; a mode is ignored", function()
    local want = { kind = "closed_pr", pr = core(142), closed_by = UNKNOWN, closed_at = 1765500001 }
    eq(want, of_detail({ kind = "closed", closed_by = UNKNOWN, closed_at = 1765500001 }))
    eq(want, of_detail({ kind = "closed", closed_by = UNKNOWN, closed_at = 1765500001 }, { kind = "snapshot" }))
  end)

  it("AD-27: the target carries the PR's core as is; base and head are never copied beside it", function()
    local got = of_detail({ kind = "open" })
    eq(nil, got.base_oid)
    eq(nil, got.head_oid)
    eq(SHA1, got.pr.base_oid)
    eq(SHA2, got.pr.head_oid)
  end)

  it("a state outside PrState is a defect, raised", function()
    local ok = pcall(of_detail, { kind = "draft" })
    truthy(not ok, "raised")
  end)

  it("property: the variant follows the state, and every state field reaches the target", function()
    local actors = { BOB, UNKNOWN, { kind = "user", login = "carol" } }
    property(200, function(rand)
      local at = rand(1, 2000000000)
      local by = actors[rand(1, #actors)]
      local states = {
        { kind = "open" },
        { kind = "merged", merged_by = by, merged_at = at },
        { kind = "closed", closed_by = by, closed_at = at },
      }
      local modes = { nil, { kind = "snapshot" }, CHECKED_OUT }
      return { n = rand(1, 99999), state = states[rand(1, 3)], mode = modes[rand(1, 3)] }
    end, function(case)
      local got = target().of_detail({ core = core(case.n), state = case.state }, case.mode)
      eq(case.state.kind .. "_pr", got.kind)
      eq(core(case.n), got.pr)
      local fields = 2
      for k, v in pairs(case.state) do
        if k ~= "kind" then
          eq(v, got[k], k)
          fields = fields + 1
        end
      end
      if got.kind == "open_pr" then
        eq(case.mode or { kind = "snapshot" }, got.mode)
        fields = fields + 1
      end
      eq(fields, vim.tbl_count(got), "no other field: " .. vim.inspect(got))
    end)
  end)
end)

-- pick_list and hidden_line -------------------------------------------------------------------------------

local VIEWER = "dana"

local function index(prs, shown, total_open)
  return { prs = prs, shown = shown or #prs, total_open = total_open or #prs }
end

local function numbers(list)
  return vim.tbl_map(function(p)
    return p.number
  end, list.prs)
end

local function mine(n, updated_at, extra)
  return summary(n, "b" .. n, updated_at, vim.tbl_extend("force", { author = { kind = "user", login = VIEWER }, viewer_is_author = true }, extra or {}))
end

local function requested(n, updated_at, extra)
  return summary(n, "b" .. n, updated_at, vim.tbl_extend("force", { review_requested = true }, extra or {}))
end

describe("target.pick_list", function()
  it("FR-024: with no open PR there is nothing to pick", function()
    eq({ kind = "none" }, target().pick_list(index({})))
  end)

  it("AS-023 FR-024: review requested first, then mine, then the rest, each most recently updated first", function()
    local prs = {
      summary(1, "a", 100),
      mine(2, 50),
      requested(3, 10),
      summary(4, "d", 300),
      requested(5, 40),
      mine(6, 70),
      summary(7, "g", 200),
    }
    local got = target().pick_list(index(prs, 7, 7))
    eq("prs", got.kind)
    eq({ 5, 3, 6, 2, 4, 7, 1 }, numbers(got))
    eq({ shown = 7, total_open = 7 }, got.count)
  end)

  it("a PR that requests my review and is mine sits with the review requests", function()
    local got = target().pick_list(index({ mine(1, 10), mine(2, 5, { review_requested = true }) }))
    eq({ 2, 1 }, numbers(got))
  end)

  it("mine is what GitHub says the viewer authored, whoever the author is named", function()
    local prs = {
      summary(1, "a", 30, { author = { kind = "unknown" }, viewer_is_author = true }),
      summary(2, "b", 40, { author = { kind = "user", login = VIEWER } }),
      summary(3, "c", 10),
    }
    eq({ 1, 2, 3 }, numbers(target().pick_list(index(prs))))
  end)

  it("equal update times order by the higher number first, so the order is total", function()
    local prs = { summary(1, "a", 5), summary(3, "c", 5), summary(2, "b", 5) }
    eq({ 3, 2, 1 }, numbers(target().pick_list(index(prs))))
  end)

  it("FR-010: the count is the index's, and the index is left as it was", function()
    local prs = { summary(1, "a", 1), summary(2, "b", 2) }
    local idx = index(prs, 2, 340)
    local before = vim.deepcopy(idx)
    local got = target().pick_list(idx)
    eq({ shown = 2, total_open = 340 }, got.count)
    eq(before, idx, "the index is not mutated")
  end)

  it("property: the pick list is a reordering of the index's PRs, grouped in pick order, newest first within a group", function()
    local logins = { VIEWER, "erin", "frank" }
    property(200, function(rand)
      local prs = {}
      for i = 1, rand(1, 12) do
        local login = logins[rand(1, #logins)]
        prs[i] = summary(i, "b" .. i, rand(1, 20), {
          author = { kind = "user", login = login },
          viewer_is_author = login == VIEWER,
          review_requested = rand(1, 3) == 1,
        })
      end
      return prs
    end, function(prs)
      local got = target().pick_list(index(prs))
      eq("prs", got.kind)
      local seen = {}
      for _, n in ipairs(numbers(got)) do
        seen[n] = (seen[n] or 0) + 1
      end
      eq(#prs, #got.prs, "every PR once")
      for _, p in ipairs(prs) do
        eq(1, seen[p.number], "PR " .. p.number)
      end
      local function group(p)
        return p.review_requested and 1 or (p.viewer_is_author and 2 or 3)
      end
      for i = 2, #got.prs do
        local a, b = got.prs[i - 1], got.prs[i]
        truthy(group(a) <= group(b), "group order at " .. i)
        if group(a) == group(b) then
          truthy(a.updated_at >= b.updated_at, "newest first at " .. i)
        end
      end
    end)
  end)
end)

describe("target.hidden_line", function()
  it("FR-010: 200 shown of 340 open reads exactly `showing 200 of 340 open PRs`", function()
    eq("showing 200 of 340 open PRs", target().hidden_line({ shown = 200, total_open = 340 }))
  end)

  it("FR-010: nothing when no PR is hidden", function()
    eq(nil, target().hidden_line({ shown = 12, total_open = 12 }))
    eq(nil, target().hidden_line({ shown = 0, total_open = 0 }))
  end)

  it("property: a line iff total_open > shown, naming both counts", function()
    property(function(rand)
      local shown = rand(0, 500)
      return { shown = shown, total_open = shown + rand(0, 3) * rand(0, 400) }
    end, function(count)
      local line = target().hidden_line(count)
      if count.total_open > count.shown then
        eq(("showing %d of %d open PRs"):format(count.shown, count.total_open), line)
      else
        eq(nil, line)
      end
    end)
  end)
end)

-- is_pr, side_commits, diff_key --------------------------------------------------------------------------

describe("target sides", function()
  local BASE, HEAD, PARENT = ("a"):rep(40), ("b"):rep(40), ("c"):rep(40)
  local FROM, TO, MB = ("1"):rep(40), ("2"):rep(40), ("3"):rep(40)
  local PR = { number = 142, base_oid = BASE, head_oid = HEAD }

  ---One target of every kind, the fields these rules read.
  local TARGETS = {
    open_pr = { kind = "open_pr", pr = PR, mode = { kind = "snapshot" } },
    merged_pr = { kind = "merged_pr", pr = PR },
    closed_pr = { kind = "closed_pr", pr = PR },
    commit = { kind = "commit", sha = HEAD, parent = PARENT },
    root_commit = { kind = "commit", sha = HEAD },
    since_last_look = { kind = "since_last_look", from = FROM, to = TO },
    branch = { kind = "branch", merge_base = MB },
  }

  it("FR-152: the PR targets review a PR; a commit, a catch-up and a branch do not", function()
    for name, t in pairs(TARGETS) do
      eq(vim.endswith(name, "_pr"), target().is_pr(t), name)
    end
  end)

  it("reads a target's kind, never a pr field another kind carries", function()
    eq(false, target().is_pr({ kind = "commit", sha = HEAD, parent = PARENT, pr = PR }))
  end)

  it("raises on a target kind outside the closed set, naming it", function()
    for _, t in ipairs({ { kind = "pr", pr = PR }, { kind = "tag", sha = HEAD }, {} }) do
      local ok, e = pcall(target().is_pr, t)
      eq(false, ok, tostring(t.kind))
      truthy(tostring(e):find("ReviewTarget kind outside the closed set: " .. tostring(t.kind), 1, true), tostring(e))
    end
  end)

  it("FR-152: each side's commit: a PR's base and head, a commit's parent and itself, a catch-up's from and to", function()
    eq({ kind = "both", base = BASE, head = HEAD }, target().side_commits(TARGETS.open_pr))
    eq({ kind = "both", base = BASE, head = HEAD }, target().side_commits(TARGETS.merged_pr))
    eq({ kind = "both", base = BASE, head = HEAD }, target().side_commits(TARGETS.closed_pr))
    eq({ kind = "both", base = PARENT, head = HEAD }, target().side_commits(TARGETS.commit))
    eq({ kind = "both", base = FROM, head = TO }, target().side_commits(TARGETS.since_last_look))
  end)

  it("FR-152: a root commit has no base commit, a branch's head is the working tree: the kind says which", function()
    eq({ kind = "root", head = HEAD }, target().side_commits(TARGETS.root_commit))
    eq({ kind = "worktree", base = MB }, target().side_commits(TARGETS.branch))
  end)

  it("tip is the commit a target ends at; a branch review's, which ends in the working tree, its HEAD", function()
    for kind, tip in pairs({ open_pr = HEAD, commit = HEAD, root_commit = HEAD, since_last_look = TO }) do
      eq(tip, target().tip(TARGETS[kind]), kind)
    end
    eq(TO, target().tip(vim.tbl_extend("force", TARGETS.branch, { head = { kind = "detached", oid = TO } })))
  end)

  it("FR-152: a diff is kept under its span: a PR's three-dot range, a commit's and a catch-up's two-dot", function()
    eq(BASE .. "..." .. HEAD, target().diff_key(TARGETS.open_pr))
    eq(BASE .. "..." .. HEAD, target().diff_key(TARGETS.merged_pr))
    eq(BASE .. "..." .. HEAD, target().diff_key(TARGETS.closed_pr))
    eq(PARENT .. ".." .. HEAD, target().diff_key(TARGETS.commit))
    eq(FROM .. ".." .. TO, target().diff_key(TARGETS.since_last_look))
  end)

  it("FR-152: no key for a span with no commit on a side: a branch's, diffed against the working tree, and a root commit's", function()
    eq(nil, target().diff_key(TARGETS.branch))
    eq(nil, target().diff_key(TARGETS.root_commit))
  end)

  it("property: two targets share a key only when they show the same commits on both sides and both review a PR or neither", function()
    local SHAS = { BASE, HEAD, PARENT, FROM }
    local function any_target(rand)
      local a, b = SHAS[rand(1, #SHAS)], SHAS[rand(1, #SHAS)]
      local k = rand(1, 6)
      if k <= 3 then
        return { kind = ({ "open_pr", "merged_pr", "closed_pr" })[k], pr = { number = 1, base_oid = a, head_oid = b } }
      elseif k == 4 then
        return { kind = "commit", sha = b, parent = rand(1, 4) > 1 and a or nil }
      elseif k == 5 then
        return { kind = "since_last_look", from = a, to = b }
      end
      return { kind = "branch", merge_base = a }
    end
    property(function(rand)
      return { any_target(rand), any_target(rand) }
    end, function(c)
      local t, u = c[1], c[2]
      local kt, ku = target().diff_key(t), target().diff_key(u)
      local st, su = target().side_commits(t), target().side_commits(u)
      eq(kt ~= nil, st.base ~= nil and st.head ~= nil, "a key iff both sides are commits")
      if kt ~= nil and kt == ku then
        eq(st, su, "one key, one span")
        eq(target().is_pr(t), target().is_pr(u), "one key, one kind of range")
      end
    end)
  end)
end)
