-- core/result: the closed error set of 13 kinds (AD-7, FR-071, SC-008): one human line per kind, with
-- every interpolated field single-lined and sanitized (AD-8), and the quiet/loud split (AD-27, FR-073).

local QUIET = { "not_git_repo", "no_github_remote", "gh_missing" }
local LOUD = {
  "gh_unauthenticated",
  "rate_limited",
  "fetch_failed",
  "pr_not_found",
  "object_missing",
  "submit_rejected",
  "submit_unknown",
  "worktree_failed",
  "reply_refused",
  "local_failed",
}

local SHA = "0123456789abcdef0123456789abcdef01234567"

-- One of every kind, its fields filled; optional fields both present and absent.
local EVERY = {
  { kind = "not_git_repo", cwd = "/home/me/scratch" },
  { kind = "no_github_remote", remotes = { "origin", "backup" } },
  { kind = "no_github_remote", remotes = {} },
  { kind = "gh_missing" },
  { kind = "gh_unauthenticated", host = "github.com" },
  { kind = "rate_limited", reset_at = 1797170730 },
  { kind = "fetch_failed", from = "github", op = "pr_index", detail = "HTTP 502" },
  { kind = "fetch_failed", from = "remote", op = "fetch_pr", detail = "could not read from remote repository" },
  { kind = "fetch_failed", from = "remote", op = "fetch", detail = "git exited 128", git_login = { host = "github.com", state = "missing" } },
  { kind = "pr_not_found", number = 999 },
  { kind = "object_missing", sha = SHA },
  { kind = "object_missing", sha = SHA, pr = 142 },
  { kind = "submit_rejected", per_thread = { { draft_id = "d1", reason = "line is not part of the diff" } }, reason = "Validation Failed" },
  { kind = "submit_rejected", per_thread = {} },
  { kind = "submit_unknown", pr = 142 },
  { kind = "submit_unknown", pr = 142, cause = "timed out after 60000 ms" },
  { kind = "submit_unknown", pr = 142, retry_after = 1797170730 },
  { kind = "worktree_failed", detail = "fatal: '/x' already exists" },
  { kind = "reply_refused", action = "reply", reason = "thread is locked" },
  { kind = "reply_refused", action = "resolve", reason = "must have write access" },
  { kind = "reply_refused", action = "unresolve", reason = "must have write access" },
  { kind = "local_failed", op = "save_review", detail = "lock wait ran out" },
}

---Whether s holds a control character, a tab included (C0, DEL, or a UTF-8-encoded C1).
local has_control = require("support.display").has_control

local function contains(haystack, needle)
  return haystack:find(needle, 1, true) ~= nil
end

local HOSTILE = { "a", "Z", " ", "\t", "é", "→", "\n", "\r\n", "\r", "\0", "\27[2J", "\127", "\194\155", "\194\133", "\226\128\168", "`" }

---@param rand fun(m?: integer, n?: integer): number
local function hostile(rand)
  local parts = {}
  for i = 1, rand(0, 12) do
    parts[i] = rand(1, 4) == 1 and string.char(rand(0, 255)) or HOSTILE[rand(1, #HOSTILE)]
  end
  return table.concat(parts)
end

---One error of `kind`, every string field hostile, integers anywhere in range, optionals sometimes absent.
local function gen_error(rand, kind)
  local function opt(v)
    return rand(1, 2) == 1 and v or nil
  end
  local function int()
    return rand(0, 4102444800)
  end
  local function strings()
    local list = {}
    for i = 1, rand(0, 4) do
      list[i] = hostile(rand)
    end
    return list
  end
  local fields = {
    not_git_repo = function()
      return { cwd = hostile(rand) }
    end,
    no_github_remote = function()
      return { remotes = strings() }
    end,
    gh_missing = function()
      return {}
    end,
    gh_unauthenticated = function()
      return { host = hostile(rand) }
    end,
    rate_limited = function()
      return { reset_at = int() }
    end,
    fetch_failed = function()
      local login = { host = hostile(rand), state = rand(1, 2) == 1 and "missing" or "refused" }
      return { from = rand(1, 2) == 1 and "github" or "remote", op = hostile(rand), detail = hostile(rand), git_login = opt(login) }
    end,
    pr_not_found = function()
      return { number = rand(1, 99999) }
    end,
    object_missing = function()
      return { sha = hostile(rand), pr = opt(rand(1, 99999)) }
    end,
    submit_rejected = function()
      local per_thread = {}
      for i = 1, rand(0, 3) do
        per_thread[i] = { draft_id = hostile(rand), reason = hostile(rand) }
      end
      return { per_thread = per_thread, reason = opt(hostile(rand)) }
    end,
    submit_unknown = function()
      return { pr = rand(1, 99999), cause = opt(hostile(rand)), retry_after = opt(int()) }
    end,
    worktree_failed = function()
      return { detail = hostile(rand) }
    end,
    reply_refused = function()
      local actions = { "reply", "resolve", "unresolve" }
      return { action = actions[rand(1, 3)], reason = hostile(rand) }
    end,
    local_failed = function()
      return { op = hostile(rand), detail = hostile(rand) }
    end,
  }
  local e = fields[kind]()
  e.kind = kind
  return e
end

local ALL_KINDS = vim.list_extend(vim.deepcopy(QUIET), LOUD)

describe("result.ok / result.err", function()
  it("wraps a value", function()
    local result = require("lookout.core.result")
    eq({ ok = true, value = 42 }, result.ok(42))
  end)

  it("wraps an error", function()
    local result = require("lookout.core.result")
    local e = { kind = "gh_missing" }
    local r = result.err(e)
    eq(false, r.ok)
    truthy(r.error == e, "the error itself is carried")
  end)
end)

describe("result.describe", function()
  for _, e in ipairs(EVERY) do
    it(("is one clean lookout line for %s %s"):format(e.kind, vim.inspect(e, { newline = " ", indent = "" })), function()
      local result = require("lookout.core.result")
      local line = result.describe(e)
      truthy(type(line) == "string", "a string")
      truthy(vim.startswith(line, "lookout: "), "prefixed: " .. line)
      truthy(not has_control(line), "no control character: " .. vim.inspect(line))
      truthy(#line > #"lookout: ", "says something")
    end)
  end

  it("has exactly one message per kind, distinct across the 13 kinds", function()
    local result = require("lookout.core.result")
    local seen, by_kind = {}, {}
    for _, e in ipairs(EVERY) do
      by_kind[e.kind] = by_kind[e.kind] or result.describe(e)
    end
    eq(13, vim.tbl_count(by_kind))
    for kind, line in pairs(by_kind) do
      truthy(not seen[line], kind .. " shares its line with " .. tostring(seen[line]))
      seen[line] = kind
    end
  end)

  it("names the directory that is not a repository", function()
    local result = require("lookout.core.result")
    local line = result.describe({ kind = "not_git_repo", cwd = "/home/me/scratch" })
    truthy(contains(line, "/home/me/scratch") and contains(line, "git repository"), line)
  end)

  it("lists the remotes that are not on GitHub", function()
    local result = require("lookout.core.result")
    local line = result.describe({ kind = "no_github_remote", remotes = { "origin", "backup" } })
    truthy(contains(line, "origin, backup") and contains(line, "GitHub"), line)
    truthy(contains(result.describe({ kind = "no_github_remote", remotes = {} }), "no remotes"))
  end)

  it("says gh is missing", function()
    local result = require("lookout.core.result")
    truthy(contains(result.describe({ kind = "gh_missing" }), "GitHub CLI (gh)"))
  end)

  it("tells how to log gh in to the host", function()
    local result = require("lookout.core.result")
    local line = result.describe({ kind = "gh_unauthenticated", host = "ghe.example.com" })
    truthy(contains(line, "gh auth login --hostname ghe.example.com"), line)
  end)

  it("shows the rate limit's reset time in UTC", function()
    local result = require("lookout.core.result")
    truthy(contains(result.describe({ kind = "rate_limited", reset_at = 0 }), "1970-01-01 00:00:00 UTC"))
    truthy(contains(result.describe({ kind = "rate_limited", reset_at = 951782400 }), "2000-02-29 00:00:00 UTC"))
    truthy(contains(result.describe({ kind = "rate_limited", reset_at = 1797170730 }), "2026-12-13 14:05:30 UTC"))
  end)

  it("property: the reset time agrees with the C library's UTC calendar", function()
    local result = require("lookout.core.result")
    property(function(rand)
      return rand(0, 4102444800)
    end, function(t)
      local want = os.date("!%Y-%m-%d %H:%M:%S UTC", t)
      local line = result.describe({ kind = "rate_limited", reset_at = t })
      truthy(contains(line, want), ("want %s in %s"):format(want, line))
    end)
  end)

  it("says in words what failed with GitHub or the git remote, and why, never lookout's name for it", function()
    local result = require("lookout.core.result")
    local function said(from, op)
      return result.describe({ kind = "fetch_failed", from = from, op = op, detail = "HTTP 502" })
    end
    eq("lookout: reading the open PRs from GitHub failed: HTTP 502", said("github", "LookoutOpenPrs"))
    eq("lookout: sending the review to GitHub failed: HTTP 502", said("github", "LookoutAddPullRequestReview"))
    eq("lookout: reading from GitHub failed: HTTP 502", said("github", "an_op_without_words"))
    eq("lookout: fetching from the git remote failed: HTTP 502", said("remote", "fetch"))
  end)

  it("says which host git could not log in to, and the command that fixes it, in place of git's words", function()
    local result = require("lookout.core.result")
    local function said(state)
      return result.describe({
        kind = "fetch_failed",
        from = "remote",
        op = "fetch",
        detail = "git exited 128: fatal: could not read Username",
        git_login = { host = "ghe.example.com", state = state },
      })
    end
    local fix = "; run gh auth setup-git --hostname ghe.example.com"
    eq("lookout: fetching from the git remote failed: git has no login for ghe.example.com" .. fix, said("missing"))
    eq("lookout: fetching from the git remote failed: ghe.example.com refused git's login" .. fix, said("refused"))
  end)

  it("names the missing PR", function()
    local result = require("lookout.core.result")
    truthy(contains(result.describe({ kind = "pr_not_found", number = 999 }), "PR #999"))
  end)

  it("names the missing object, and its PR when known", function()
    local result = require("lookout.core.result")
    local bare = result.describe({ kind = "object_missing", sha = SHA })
    local with_pr = result.describe({ kind = "object_missing", sha = SHA, pr = 142 })
    local caused = result.describe({ kind = "object_missing", sha = SHA, pr = 142, cause = "git exited 128:\nCould not resolve host" })
    eq(with_pr .. ": git exited 128: Could not resolve host", caused, "why the refetch failed, on the one line")
    truthy(contains(bare, SHA) and not contains(bare, "#"), bare)
    truthy(contains(with_pr, SHA) and contains(with_pr, "PR #142"), with_pr)
  end)

  it("shows GitHub's reason for each rejected thread, and that nothing posted", function()
    local result = require("lookout.core.result")
    local line = result.describe({
      kind = "submit_rejected",
      reason = "Validation Failed",
      per_thread = {
        { draft_id = "d1", reason = "line is not part of the diff" },
        { draft_id = "d2", reason = "path not found" },
      },
    })
    truthy(contains(line, "Validation Failed"), line)
    truthy(contains(line, "2 comments refused"), line)
    truthy(contains(line, "line is not part of the diff") and contains(line, "path not found"), line)
    truthy(contains(line, "nothing was posted"), line)
    local one = result.describe({ kind = "submit_rejected", per_thread = { { draft_id = "d1", reason = "x" } } })
    truthy(contains(one, "1 comment refused: x"), one)
  end)

  it("says an unknown submission may have posted, and when it can post again", function()
    local result = require("lookout.core.result")
    local bare = result.describe({ kind = "submit_unknown", pr = 142 })
    local timed = result.describe({ kind = "submit_unknown", pr = 142, retry_after = 1797170730 })
    truthy(contains(bare, "PR #142") and contains(bare, "may have posted") and not contains(bare, "UTC"), bare)
    truthy(contains(timed, "2026-12-13 14:05:30 UTC"), timed)
  end)

  it("names why a submission's outcome is unknown, and only when there is something to name", function()
    local result = require("lookout.core.result")
    local bare = result.describe({ kind = "submit_unknown", pr = 142 })
    eq(bare .. "; the cause: timed out after 500 ms", result.describe({ kind = "submit_unknown", pr = 142, cause = "timed out after 500 ms" }))
    eq(bare, result.describe({ kind = "submit_unknown", pr = 142, cause = " \n" }))
  end)

  it("names the private checkout failure", function()
    local result = require("lookout.core.result")
    local line = result.describe({ kind = "worktree_failed", detail = "already exists" })
    truthy(contains(line, "private checkout") and contains(line, "already exists"), line)
  end)

  it("names the refused action and GitHub's reason", function()
    local result = require("lookout.core.result")
    local reply = result.describe({ kind = "reply_refused", action = "reply", reason = "locked" })
    local resolve = result.describe({ kind = "reply_refused", action = "resolve", reason = "locked" })
    local unresolve = result.describe({ kind = "reply_refused", action = "unresolve", reason = "locked" })
    truthy(contains(reply, "reply") and contains(reply, "locked"), reply)
    truthy(contains(resolve, "resolve") and contains(unresolve, "unresolve"), resolve .. " / " .. unresolve)
    eq(3, vim.tbl_count({ [reply] = true, [resolve] = true, [unresolve] = true }), "one line per action")
  end)

  it("says in words which local work failed, and why, never lookout's name for it", function()
    local result = require("lookout.core.result")
    local line = result.describe({ kind = "local_failed", op = "resolve_rev", detail = "unknown revision main~99" })
    eq("lookout: looking up the revision failed: unknown revision main~99", line)
    eq("lookout: saving the review failed: disk full", result.describe({ kind = "local_failed", op = "store.save", detail = "disk full" }))
    eq(
      "lookout: local operation an_op_without_words failed: why",
      result.describe({ kind = "local_failed", op = "an_op_without_words", detail = "why" }),
      "the only trace of an op nobody gave words"
    )
  end)

  it("drops the separator when a detail cleans to nothing", function()
    local result = require("lookout.core.result")
    eq("lookout: the private checkout failed", result.describe({ kind = "worktree_failed", detail = "\n\27" }))
  end)

  it("cleans every interpolated field: hostile text arrives single-lined and sanitized", function()
    local result = require("lookout.core.result")
    local line = result.describe({ kind = "reply_refused", action = "reply", reason = "bad\n\27[31mthing\r\n  done\0" })
    truthy(contains(line, "bad [31mthing done"), line)
    truthy(not has_control(line), vim.inspect(line))
  end)

  it("property: one clean line for every kind with fuzzed fields", function()
    local result = require("lookout.core.result")
    property(300, function(rand)
      return gen_error(rand, ALL_KINDS[rand(1, #ALL_KINDS)])
    end, function(e)
      local line = result.describe(e)
      truthy(vim.startswith(line, "lookout: "), "prefixed: " .. vim.inspect(line))
      truthy(not has_control(line), "control character in " .. vim.inspect(line))
    end)
  end)

  it("collapses a field's tabs and runs of whitespace to single spaces", function()
    local result = require("lookout.core.result")
    eq(
      "lookout: the private checkout failed: a b c",
      result.describe({ kind = "worktree_failed", detail = "\ta\t\tb \t c\t" })
    )
  end)

  it("refuses a kind outside the closed set", function()
    local result = require("lookout.core.result")
    truthy(not pcall(result.describe, { kind = "nope" }))
    truthy(not pcall(result.describe, {}))
  end)
end)

describe("result.reason", function()
  it("is describe's line without the lookout prefix, for every kind", function()
    local result = require("lookout.core.result")
    for _, e in ipairs(EVERY) do
      eq(result.describe(e), "lookout: " .. result.reason(e), e.kind)
    end
  end)

  it("refuses a kind outside the closed set", function()
    local result = require("lookout.core.result")
    truthy(not pcall(result.reason, { kind = "nope" }))
  end)
end)

describe("result.split", function()
  ---A draw that always answers its lower bound, so gen_error builds one fixed error per kind: split reads
  ---only the kind, and a failure here names the exact error without a seed to replay.
  local function first(a, b)
    return b and a or 1
  end

  it("three kinds are quiet", function()
    local result = require("lookout.core.result")
    for _, kind in ipairs(QUIET) do
      local e = gen_error(first, kind)
      local s = result.split(e)
      eq("quiet", s.kind, kind)
      truthy(s.error == e, kind .. ": the error itself is carried")
    end
  end)

  it("the other ten kinds are loud", function()
    local result = require("lookout.core.result")
    eq(10, #LOUD)
    for _, kind in ipairs(LOUD) do
      local e = gen_error(first, kind)
      local s = result.split(e)
      eq("loud", s.kind, kind)
      truthy(s.error == e, kind .. ": the error itself is carried")
    end
  end)

  it("refuses a kind outside the closed set", function()
    local result = require("lookout.core.result")
    truthy(not pcall(result.split, { kind = "nope" }))
  end)
end)

describe("result.first_failure", function()
  local result = require("lookout.core.result")

  it("is the first Result that failed, none when every one succeeded", function()
    local first, second = result.err({ kind = "gh_missing" }), result.err({ kind = "not_a_repo" })
    eq(first, result.first_failure({ result.ok(nil), first, second }))
    eq(nil, result.first_failure({ result.ok(1), result.ok(false) }))
    eq(nil, result.first_failure({}))
  end)
end)
