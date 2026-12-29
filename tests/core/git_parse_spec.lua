-- core/git_parse: git's output and exit, read into lookout's typed answers (AD-2, FR-004). Pure: every
-- case here is a plain string or a plain ProcessOutput table, with no git process, buffer or temporary
-- repository (AS-001, SC-009). The raw diff and log fixtures are the exact bytes a real git printed for
-- the scenario each names (captured once, kept as literals); the rest are the shapes git's documented
-- formats take, and the malformed output a broken or foreign git could print.
--
-- shell/git.lua runs the argv and hands these rules the output; tests/shell/git_spec.lua keeps what only
-- a process can show (exits real git gives, timeouts, object_missing probes, effects on the repository).

local function gp()
  return require("lookout.core.git_parse")
end

local results = require("support.results")
local value_of, error_of = results.value_of, results.error_of

local NUL = "\0"
local ZERO = ("0"):rep(40)
local SHA = ("ab"):rep(20)

---Plain ProcessOutput data, as shell/process answers it.
---@param code integer
---@param stdout string?
---@param stderr string?
---@return lookout.ProcessOutput
local function out(code, stdout, stderr)
  return { code = code, stdout = stdout or "", stderr = stderr or "", timed_out = false }
end

---The detail of a local_failed refusal of `op` for output that did not parse.
---@param r lookout.Result
---@param op string
---@param what string
---@return string
local function unexpected_detail(r, op, what)
  local e = error_of(r, what, "local_failed")
  eq(op, e.op, what .. ": op")
  truthy(vim.startswith(e.detail, "unexpected git output: "), what .. ": detail " .. e.detail)
  return e.detail
end

---`fields` NUL-terminated, as -z output frames them.
---@param fields string[]
---@return string
local function z(fields)
  return #fields == 0 and "" or (table.concat(fields, NUL) .. NUL)
end

-- AS-001 -----------------------------------------------------------------------------------------------

describe("core/git_parse is decided from plain strings", function()
  it("AS-001: every git output rule answers from a plain string, and loading them reaches only the functional core", function()
    -- Load git_parse afresh, with every lookout module unloaded, to see everything it pulls in; then put
    -- the modules other specs hold back, so none of them sees a second copy.
    local saved = {}
    for name, mod in pairs(package.loaded) do
      if vim.startswith(name, "lookout") then
        saved[name] = mod
      end
    end
    for name in pairs(saved) do
      package.loaded[name] = nil
    end
    local loaded_ok, fresh = pcall(require, "lookout.core.git_parse")
    local pulled = {}
    for name in pairs(package.loaded) do
      if vim.startswith(name, "lookout") then
        pulled[#pulled + 1] = name
      end
    end
    for _, name in ipairs(pulled) do
      package.loaded[name] = nil
    end
    for name, mod in pairs(saved) do
      package.loaded[name] = mod
    end
    truthy(loaded_ok, "git_parse loads: " .. tostring(fresh))
    table.sort(pulled)
    for _, name in ipairs(pulled) do
      truthy(vim.startswith(name, "lookout.core."), "git_parse reaches " .. name .. " (" .. table.concat(pulled, ", ") .. ")")
    end

    local m = gp()
    local answers = {
      parse_lines = m.parse_lines("a\r\nb\n"),
      sha_line = m.sha_line("merge_base", SHA .. "\n"),
      parse_paths = m.parse_paths("/top\n/top/.git\n"),
      head_state = m.head_state(out(0, "refs/heads/main\n"), out(0, SHA .. "\n")),
      parse_remotes = m.parse_remotes(z({ "remote.origin.url\nhttps://github.com/o/n.git" })),
      parse_remote_heads = m.parse_remote_heads("refs/remotes/origin/HEAD\0refs/remotes/origin/main\n"),
      parse_refs = m.parse_refs("list_refs", SHA .. " refs/lookout/pr/1\n"),
      raw_changes = m.raw_changes(false)(z({ (":100644 100644 %s %s M"):format(ZERO, SHA), "a.txt" })),
      parse_log = m.parse_log(z({ SHA, "", "1", "A", "subject", "" })),
      parse_worktrees = m.parse_worktrees(z({ "worktree /top", "HEAD " .. SHA, "branch refs/heads/main", "" })),
      parse_generated = m.parse_generated(z({ "gen.lua", "linguist-generated", "set" })),
      parse_count = m.parse_count("2\n"),
      ancestry = m.ancestry(out(1)),
      resolved = m.resolved("main", out(0, SHA .. "\n")),
      head_and_remotes = m.head_and_remotes({
        symbolic = out(0, "refs/heads/main\n"),
        resolved = out(0, SHA .. "\n"),
        remotes = out(1),
        remote_heads = out(0),
      }),
      missing_commit = m.missing_commit("show", SHA, out(1)),
      parse_worktree_state = m.parse_worktree_state(""),
      version = m.version(out(0, "git version 2.39.5\n"), vim.version.parse),
    }
    for name, r in pairs(answers) do
      value_of(r, name)
    end
    eq({ "a", "b" }, m.lines_of("a\r\nb\n"))
    eq({ "a", "b" }, m.nul_fields("a\0b\0"))
    eq("git exited 1", m.exit_detail(out(1)))
  end)
end)

-- framing ----------------------------------------------------------------------------------------------

describe("git_parse.lines_of and parse_lines", function()
  it("splits on LF and CRLF alike, dropping only the line ending", function()
    eq({ "one", "two", "three" }, gp().lines_of("one\ntwo\r\nthree\n"))
    eq({ "a\rb", "c\r" }, gp().lines_of("a\rb\nc\r\r\n"), "a CR inside a line, or before CRLF, stays")
  end)

  it("keeps a last line without an ending, and reads nothing from empty output", function()
    eq({ "one", "no newline" }, gp().lines_of("one\nno newline"))
    eq({}, gp().lines_of(""))
    eq({ "" }, gp().lines_of("\n"), "one empty line")
    eq({ "", "" }, gp().lines_of("\n\r\n"))
  end)

  it("parse_lines answers the lines as an ok Result", function()
    eq({ "line 1", "", "\tindented" }, value_of(gp().parse_lines("line 1\r\n\n\tindented\n")))
    eq({}, value_of(gp().parse_lines("")))
  end)

  it("round-trips any lines framed with LF or CRLF, whichever each line ends with", function()
    local ALPHABET = { "a", "z", " ", "\t", "\r", "\0", "é", "/", "" }
    property(function(rand)
      local lines, framed = {}, {}
      for i = 1, rand(0, 8) do
        local chars = {}
        for k = 1, rand(0, 6) do
          chars[k] = ALPHABET[rand(1, #ALPHABET)]
        end
        local line = table.concat(chars)
        if line:sub(-1) == "\r" then -- a trailing CR is part of the ending, not of the line
          line = line .. "x"
        end
        lines[i] = line
        framed[i] = line .. (rand(1, 2) == 1 and "\n" or "\r\n")
      end
      return { lines = lines, stdout = table.concat(framed) }
    end, function(case)
      eq(case.lines, gp().lines_of(case.stdout))
    end)
  end)
end)

describe("git_parse.nul_fields", function()
  it("splits NUL-terminated fields, keeping LF and CR inside a field", function()
    eq({ "a", "b\nc", "d\r" }, gp().nul_fields("a\0b\nc\0d\r\0"))
    eq({ "a", "" }, gp().nul_fields("a\0\0"), "an empty field before the terminator stays")
  end)

  it("keeps a last field without its terminator, and reads nothing from empty output", function()
    eq({ "a", "unterminated" }, gp().nul_fields("a\0unterminated"))
    eq({}, gp().nul_fields(""))
    eq({ "" }, gp().nul_fields("\0"))
  end)

  it("round-trips any fields -z frames, empty fields and line breaks included", function()
    local ALPHABET = { "a", "Z", " ", "\n", "\r\n", "\t", "é", ":", "" }
    property(function(rand)
      local fields = {}
      for i = 1, rand(0, 8) do
        local chars = {}
        for k = 1, rand(0, 5) do
          chars[k] = ALPHABET[rand(1, #ALPHABET)]
        end
        fields[i] = table.concat(chars)
      end
      return fields
    end, function(fields)
      eq(fields, gp().nul_fields(z(fields)))
    end)
  end)
end)

describe("git_parse.parse_all", function()
  it("answers every element parsed, in order; none for an empty list", function()
    local path = require("lookout.core.path")
    eq({ "a.txt", "src/b.lua" }, value_of(gp().parse_all("diff_files", { "a.txt", "src/b.lua" }, path.repo_path)))
    eq({}, value_of(gp().parse_all("diff_files", {}, path.repo_path)))
  end)

  it("refuses the whole list as op's unexpected output at the first element that fails", function()
    local path = require("lookout.core.path")
    local seen = {}
    local r = gp().parse_all("log", { SHA, "nope", "also nope" }, function(v)
      seen[#seen + 1] = v
      return path.sha(v)
    end)
    local detail = unexpected_detail(r, "log", "a list with a bad element")
    eq("unexpected git output: not a full object id (40 or 64 hex characters): nope", detail)
    eq({ SHA, "nope" }, seen, "stops at the first failure")
  end)
end)

-- single values ------------------------------------------------------------------------------------------

describe("git_parse.sha_line", function()
  it("answers one object id, trimmed and lowercase, SHA-1 or SHA-256", function()
    eq(SHA, value_of(gp().sha_line("merge_base", "  " .. SHA:upper() .. "\r\n")))
    local sha256 = ("cd"):rep(32)
    eq(sha256, value_of(gp().sha_line("hash_object", sha256 .. "\n")))
  end)

  it("refuses anything else as op's unexpected output", function()
    for _, stdout in ipairs({ "not-an-id\n", "", SHA:sub(2) .. "\n", SHA .. "\n" .. SHA .. "\n" }) do
      unexpected_detail(gp().sha_line("hash_object", stdout), "hash_object", vim.inspect(stdout))
    end
  end)
end)

describe("git_parse.parse_count", function()
  it("answers rev-list --count's number", function()
    eq(0, value_of(gp().parse_count("0\n")))
    eq(42, value_of(gp().parse_count("42\r\n")))
  end)

  it("refuses output that is not a count, naming it", function()
    eq("unexpected git output: not a count: many", unexpected_detail(gp().parse_count("many\n"), "rev_list_count", "many"))
    for _, stdout in ipairs({ "", "-1\n", "1.5\n", "1 2\n" }) do
      unexpected_detail(gp().parse_count(stdout), "rev_list_count", vim.inspect(stdout))
    end
  end)
end)

-- facts: where the checkout is and where HEAD is ----------------------------------------------------------

describe("git_parse.parse_paths", function()
  it("answers the toplevel and the common directory, LF or CRLF", function()
    eq({ toplevel = "/work/repo", common_dir = "/work/repo/.git" }, value_of(gp().parse_paths("/work/repo\n/work/repo/.git\n")))
    eq({ toplevel = "/w t", common_dir = "/c" }, value_of(gp().parse_paths("/w t\r\n/c\r\n")))
  end)

  it("refuses anything but two absolute paths as facts' unexpected output", function()
    for _, stdout in ipairs({ "relative/top\n/common\n", "/top\nrelative\n", "/top\n", "/a\n/b\n/c\n", "" }) do
      unexpected_detail(gp().parse_paths(stdout), "facts", vim.inspect(stdout))
    end
  end)
end)

describe("git_parse.head_state", function()
  -- symbolic: `symbolic-ref --quiet HEAD` (exit 1: detached); resolved: `rev-parse HEAD^{commit}` (exit 1:
  -- no commit).

  it("answers a branch with its commit", function()
    eq({ kind = "branch", name = "main", oid = SHA }, value_of(gp().head_state(out(0, "refs/heads/main\n"), out(0, SHA:upper() .. "\n"))))
    eq({ kind = "branch", name = "feature/x", oid = SHA }, value_of(gp().head_state(out(0, "refs/heads/feature/x\r\n"), out(0, SHA .. "\n"))))
  end)

  it("answers a detached HEAD with its commit and no name", function()
    eq({ kind = "detached", oid = SHA }, value_of(gp().head_state(out(1), out(0, SHA .. "\n"))))
  end)

  it("answers an unborn branch by name", function()
    eq({ kind = "unborn", name = "main" }, value_of(gp().head_state(out(0, "refs/heads/main\n"), out(1, "", "fatal: ambiguous argument"))))
  end)

  it("refuses a HEAD naming neither a branch nor a commit, and a commit that is not an id", function()
    eq("unexpected git output: HEAD names neither a branch nor a commit", unexpected_detail(gp().head_state(out(1), out(1)), "facts", "neither"))
    unexpected_detail(gp().head_state(out(0, "refs/heads/main\n"), out(0, "HEAD\n")), "facts", "not an id")
    unexpected_detail(gp().head_state(out(1), out(0, "")), "facts", "no output")
  end)

  it("answers any other exit of either read as facts' failure, carrying git's exit", function()
    for _, pair in ipairs({
      { out(128, "", "fatal: not a git repository"), out(0, SHA .. "\n") },
      { out(0, "refs/heads/main\n"), out(128, "", "fatal: not a git repository") },
    }) do
      local e = error_of(gp().head_state(pair[1], pair[2]), "a failing read", "local_failed")
      eq({ kind = "local_failed", op = "facts", detail = "git exited 128: fatal: not a git repository" }, e)
    end
  end)
end)

describe("git_parse.head_and_remotes", function()
  -- the four reads facts makes: symbolic-ref, rev-parse HEAD^{commit}, the remote URLs, the remote HEADs
  local BRANCH, RESOLVED = out(0, "refs/heads/main\n"), out(0, SHA .. "\n")
  local REMOTES = out(0, z({ "remote.origin.url\n/srv/origin.git" }))
  local HEADS = out(0, "refs/remotes/origin/HEAD\0refs/remotes/origin/main\n")

  ---The answer for a branch with one remote, its reads replaced by those `changed` names.
  ---@param changed table<string, lookout.ProcessOutput>
  ---@return lookout.Result
  local function read(changed)
    return gp().head_and_remotes(vim.tbl_extend("force", { symbolic = BRANCH, resolved = RESOLVED, remotes = REMOTES, remote_heads = HEADS }, changed))
  end

  it("answers HEAD, the remotes and their tracking HEADs together", function()
    eq({
      head = { kind = "branch", name = "main", oid = SHA },
      remotes = { { name = "origin", url = "/srv/origin.git" } },
      remote_heads = { origin = "main" },
    }, value_of(read({})))
  end)

  it("answers config's exit 1, no remote URL configured, as no remote", function()
    eq({ head = { kind = "unborn", name = "main" }, remotes = {}, remote_heads = {} },
      value_of(read({ resolved = out(1), remotes = out(1), remote_heads = out(0) })))
  end)

  it("answers any other failing exit of the remote reads as facts' failure, before HEAD is read", function()
    for _, case in ipairs({
      { remotes = out(2, "", "error: bad config"), heads = HEADS, detail = "git exited 2: error: bad config" },
      { remotes = REMOTES, heads = out(1), detail = "git exited 1" },
      { remotes = out(128, "", "fatal: remotes"), heads = out(128, "", "fatal: heads"), detail = "git exited 128: fatal: remotes" },
    }) do
      eq({ kind = "local_failed", op = "facts", detail = case.detail },
        error_of(read({ symbolic = out(1), resolved = out(1), remotes = case.remotes, remote_heads = case.heads }), case.detail, "local_failed"))
    end
  end)

  it("refuses the first read that does not parse, HEAD before the remotes before their HEADs", function()
    local bad_remotes, bad_heads = out(0, z({ "core.bare\nfalse" })), out(0, "nonsense\n")
    local neither = read({ symbolic = out(1), resolved = out(1), remotes = bad_remotes, remote_heads = bad_heads })
    eq("unexpected git output: HEAD names neither a branch nor a commit", unexpected_detail(neither, "facts", "HEAD"))
    local remotes = read({ remotes = bad_remotes, remote_heads = bad_heads })
    eq("unexpected git output: not a remote URL: core.bare\nfalse", unexpected_detail(remotes, "facts", "remotes"))
    local heads = read({ remote_heads = bad_heads })
    eq("unexpected git output: not a remote HEAD: nonsense", unexpected_detail(heads, "facts", "remote HEADs"))
  end)
end)

describe("git_parse.parse_remotes", function()
  it("answers each remote with its URL, in config order", function()
    local stdout = z({
      "remote.origin.url\nhttps://github.com/o/n.git",
      "remote.up.stream.url\n/srv/up.stream.git",
    })
    eq({ { name = "origin", url = "https://github.com/o/n.git" }, { name = "up.stream", url = "/srv/up.stream.git" } }, value_of(gp().parse_remotes(stdout)))
  end)

  it("answers a remote with several URLs once, with its first, the one git fetches from", function()
    local stdout = z({
      "remote.origin.url\n/srv/origin.git",
      "remote.mirror.url\n/srv/mirror.git",
      "remote.origin.url\n/srv/second.git",
    })
    eq({ { name = "origin", url = "/srv/origin.git" }, { name = "mirror", url = "/srv/mirror.git" } }, value_of(gp().parse_remotes(stdout)))
  end)

  it("answers no remote for empty output, and an empty URL as stored", function()
    eq({}, value_of(gp().parse_remotes("")))
    eq({ { name = "origin", url = "" } }, value_of(gp().parse_remotes(z({ "remote.origin.url\n" }))))
  end)

  it("refuses a record that is not a remote URL", function()
    for _, record in ipairs({ "remote.origin.url", "remote..url\nx", "core.bare\nfalse", "remote.origin.pushurl\nx" }) do
      unexpected_detail(gp().parse_remotes(z({ record })), "facts", vim.inspect(record))
    end
  end)
end)

describe("git_parse.parse_remote_heads", function()
  it("answers each remote's tracking HEAD by the branch it names", function()
    local stdout = "refs/remotes/origin/HEAD\0refs/remotes/origin/main\nrefs/remotes/up.stream/HEAD\0refs/remotes/up.stream/dev/next\r\n"
    eq({ origin = "main", ["up.stream"] = "dev/next" }, value_of(gp().parse_remote_heads(stdout)))
  end)

  it("names no branch for a HEAD that is not a symbolic ref, or one naming another remote's branch", function()
    eq({}, value_of(gp().parse_remote_heads("refs/remotes/origin/HEAD\0\n")))
    eq({}, value_of(gp().parse_remote_heads("refs/remotes/o.r/HEAD\0refs/remotes/oxr/main\n")), "a remote name is matched literally")
    eq({}, value_of(gp().parse_remote_heads("")))
  end)

  it("refuses a line that is not a remote HEAD", function()
    for _, line in ipairs({ "refs/heads/main\0\n", "refs/remotes/origin/HEAD\n", "nonsense\n" }) do
      unexpected_detail(gp().parse_remote_heads(line), "facts", vim.inspect(line))
    end
  end)
end)

-- refs and ancestry ---------------------------------------------------------------------------------------

describe("git_parse.parse_refs", function()
  it("answers each ref with its object id, lowercase, in git's order", function()
    local other = ("cd"):rep(20)
    eq({ { ref = "refs/lookout/base/1", oid = SHA }, { ref = "refs/lookout/pr/1", oid = other } },
      value_of(gp().parse_refs("list_refs", SHA:upper() .. " refs/lookout/base/1\n" .. other .. " refs/lookout/pr/1\r\n")))
    eq({}, value_of(gp().parse_refs("read_ref", "")))
  end)

  it("refuses a line that is not an id and a ref as the op's unexpected output", function()
    for _, line in ipairs({ "nonsense\n", SHA .. " heads/main\n", "abc refs/lookout/pr/1\n", SHA .. " refs/lookout/a b\n" }) do
      unexpected_detail(gp().parse_refs("delete_ref", line), "delete_ref", vim.inspect(line))
    end
  end)
end)

describe("git_parse.ancestry and resolved", function()
  it("ancestry: exit 0 is an ancestor, exit 1 is not, any other exit is no answer", function()
    eq(true, value_of(gp().ancestry(out(0))))
    eq(false, value_of(gp().ancestry(out(1))))
    eq(nil, gp().ancestry(out(128, "", "fatal: bad object")))
  end)

  it("resolved: exit 0 answers the commit, exit 1 names the revision as no commit, any other exit is no answer", function()
    eq(SHA, value_of(gp().resolved("main", out(0, SHA .. "\n"))))
    eq({ kind = "local_failed", op = "resolve_rev", detail = "no-such-branch names no commit" },
      error_of(gp().resolved("no-such-branch", out(1)), "exit 1", "local_failed"))
    unexpected_detail(gp().resolved("main", out(0, "main\n")), "resolve_rev", "not an id")
    eq(nil, gp().resolved("main", out(128, "", "fatal: bad revision")))
  end)
end)

describe("git_parse.missing_commit", function()
  -- the probe: `rev-parse --verify --quiet <sha>^{commit}`, asked once a read naming the commit has failed
  it("answers the commit, lowercase, when the probe exits 1, and none when it exits 0", function()
    eq(SHA, value_of(gp().missing_commit("show", SHA:upper(), out(1, "", "fatal: Needed a single revision"))))
    eq(nil, value_of(gp().missing_commit("show", SHA, out(0, SHA .. "\n"))))
  end)

  it("answers any other exit as op's failure, carrying git's exit", function()
    eq({ kind = "local_failed", op = "check_attr", detail = "git exited 128: fatal: bad config" },
      error_of(gp().missing_commit("check_attr", SHA, out(128, "", "fatal: bad config")), "exit 128", "local_failed"))
  end)
end)

-- diff_files ------------------------------------------------------------------------------------------------

-- Real git (2.x) `diff --raw --no-abbrev -z --find-renames --find-copies base head` over a commit that edits
-- a.txt, copies it to b.txt, deletes gone.txt, moves old.txt to moved.txt and edits it, and turns t.txt into
-- a symlink: one M, C, D, R and T record, in git's order.
local A_BASE = "0ff3bbb9c8bba2291654cd64067fa417ff54c508"
local A_HEAD = "fb3ced1321c7d806b0f9cfa5c982dcbb6b9bb273"
local MOVED = "3f95dd9ab93b16c13662a2e3a18bfe7ff7ce9037"
local LINK = "8d14cbf983b3fad683171c9418998d9f68340823"
local RAW = z({
  ":100644 100644 " .. A_BASE .. " " .. A_HEAD .. " M", "a.txt",
  ":100644 100644 " .. A_BASE .. " " .. A_BASE .. " C100", "a.txt", "b.txt",
  ":100644 000000 286c5f5776916d7d7d5849988ca9d83e722cf9c2 " .. ZERO .. " D", "gone.txt",
  ":100644 100644 347148c59f4ca94efc136e54744a539662ca6a03 " .. MOVED .. " R094", "old.txt", "moved.txt",
  ":100644 120000 587be6b4c3f93f93c489c0111bba5596147a26cb " .. LINK .. " T", "t.txt",
})

-- Real git (2.56.1) `diff --raw --no-abbrev -z --find-renames --find-copies` while a merge is stopped at a
-- conflict in c.txt, which both sides changed. Against HEAD's commit, as diff_files asks, git compares the
-- working tree's file and prints M; naming no commit it prints the unmerged path (U) and then the change
-- from HEAD's side; with --cached it prints the unmerged path alone.
local OURS = "ba2906d0666cf726c7eaadd2cd3db615dedfdf3a"
local CONFLICT = z({ ":100644 100644 " .. OURS .. " " .. ZERO .. " M", "c.txt" })
local CONFLICT_NO_COMMIT = z({
  ":000000 100644 " .. ZERO .. " 58487cfd955bc7f0a5e8759b9820b1144c8e8cfa U", "c.txt",
  ":100644 100644 " .. OURS .. " " .. ZERO .. " M", "c.txt",
})
local CONFLICT_CACHED = z({ ":100644 000000 " .. OURS .. " " .. ZERO .. " U", "c.txt" })

describe("git_parse.raw_changes", function()
  it("answers each change with its status and the head side's blob; a rename and a copy name where they came from", function()
    eq({
      { path = "a.txt", status = "M", blob = A_HEAD },
      { path = "b.txt", previous_path = "a.txt", status = "C", blob = A_BASE },
      { path = "gone.txt", status = "D" },
      { path = "moved.txt", previous_path = "old.txt", status = "R", blob = MOVED },
      { path = "t.txt", status = "M", blob = LINK },
    }, value_of(gp().raw_changes(false)(RAW)))
  end)

  it("answers a path in a merge conflict as modified, with no blob, from what git prints during one", function()
    local modified = { path = "c.txt", status = "M" }
    eq({ modified }, value_of(gp().raw_changes(true)(CONFLICT)), "against HEAD's commit")
    eq({ modified, modified }, value_of(gp().raw_changes(true)(CONFLICT_NO_COMMIT)), "naming no commit: U, then M")
    eq({ modified }, value_of(gp().raw_changes(false)(CONFLICT_CACHED)), "U in the index: its zero id names no blob")
  end)

  it("answers the head side's blob in lowercase", function()
    eq({ { path = "c.txt", status = "A", blob = SHA } }, value_of(gp().raw_changes(false)(z({ ":000000 100644 " .. ZERO .. " " .. SHA:upper() .. " A", "c.txt" }))))
  end)

  it("names no blob against the working tree, also where git prints an id", function()
    eq({
      { path = "a.txt", status = "M" },
      { path = "b.txt", previous_path = "a.txt", status = "C" },
      { path = "gone.txt", status = "D" },
      { path = "moved.txt", previous_path = "old.txt", status = "R" },
      { path = "t.txt", status = "M" },
    }, value_of(gp().raw_changes(true)(RAW)))
  end)

  it("answers no change for empty output", function()
    eq({}, value_of(gp().raw_changes(false)("")))
    eq({}, value_of(gp().raw_changes(true)("")))
  end)

  it("refuses output that is not raw diff records as diff_files' unexpected output", function()
    local HEADER = (":100644 100644 %s %s"):format(SHA, ("cd"):rep(20)) -- a raw record's header, before its status
    for _, stdout in ipairs({
      HEADER .. " X\0a.txt\0", -- a status git does not print
      HEADER .. " R100\0old.txt\0", -- a rename with one path
      HEADER .. " M\0", -- a record with no path
      HEADER .. " M\0/abs.txt\0", -- an absolute path
      HEADER .. " M\0../up.txt\0", -- a path escaping the repository
      HEADER .. " R100\0/abs.txt\0new.txt\0", -- a rename from an absolute path
      HEADER .. " R100\0../up.txt\0new.txt\0", -- a rename from a path escaping the repository
      HEADER .. " C100\0/abs.txt\0new.txt\0", -- a copy from an absolute path
      HEADER .. " C100\0../up.txt\0new.txt\0", -- a copy from a path escaping the repository
      "M\0a.txt\0", -- a --name-status record, which names no object id
      ":100644 100644 " .. SHA .. " not-an-id M\0a.txt\0",
      ":100644 100644 " .. SHA .. " abc M\0a.txt\0", -- hex, but not a full id
    }) do
      unexpected_detail(gp().raw_changes(false)(stdout), "diff_files", vim.inspect(stdout))
    end
  end)
end)

-- log -------------------------------------------------------------------------------------------------------

-- Real git `log -z` in gitcmd's format (%H %P %ct %an %s %b) over two commits: "Touch notes", whose message
-- has no body, and its parent "Add notes", whose body has two paragraphs.
local TOUCH = "639ead7fc602e6c2e0bd1c309e0c40812bc37e51"
local NOTES = "599f925cf6be4347202a9341bb9e9b5543890a24"
local NOTES_PARENT = "000fea6a92431b3be5f4dc4647255523566e3e17"
local BODY = "The first line of the body.\nThe second line.\n\nA second paragraph, after a blank line.\n"
local LOG = z({
  TOUCH, NOTES, "1700000000", "Lookout Test", "Touch notes", "",
  NOTES, NOTES_PARENT, "1700000000", "Lookout Test", "Add notes", BODY,
})

describe("git_parse.parse_log", function()
  it("answers each commit newest first with parents, time, author, subject and body as %b prints it", function()
    eq({
      { sha = TOUCH, parents = { NOTES }, at = 1700000000, author = "Lookout Test", subject = "Touch notes", body = "" },
      { sha = NOTES, parents = { NOTES_PARENT }, at = 1700000000, author = "Lookout Test", subject = "Add notes", body = BODY },
    }, value_of(gp().parse_log(LOG)))
  end)

  it("answers a root commit with no parents and a merge with each of its parents", function()
    local other = ("cd"):rep(20)
    eq({
      { sha = SHA, parents = { other, NOTES }, at = 5, author = "A", subject = "Merge", body = "" },
      { sha = other, parents = {}, at = 0, author = "", subject = "", body = "" },
    }, value_of(gp().parse_log(z({ SHA:upper(), other .. " " .. NOTES:upper(), "5", "A", "Merge", "", other, "", "0", "", "", "" }))))
    eq({}, value_of(gp().parse_log("")))
  end)

  it("refuses records that are not six fields per commit, or whose id, parents or time do not parse", function()
    eq("unexpected git output: 2 fields, not 6 per commit", unexpected_detail(gp().parse_log(SHA .. "\0\0"), "log", "two fields"))
    for _, stdout in ipairs({
      z({ SHA, "", "soon", "Lookout Test", "subject", "body\n" }), -- not a commit time
      z({ SHA, "", "-1", "Lookout Test", "subject", "" }),
      z({ SHA, "not-a-parent", "1", "Lookout Test", "subject", "" }),
      z({ "not-a-sha", "", "1", "Lookout Test", "subject", "" }),
      z({ SHA, "", "1", "Lookout Test", "subject" }), -- five fields: the body's is missing
    }) do
      unexpected_detail(gp().parse_log(stdout), "log", vim.inspect(stdout))
    end
  end)
end)

-- worktrees ---------------------------------------------------------------------------------------------------

describe("git_parse.parse_worktrees", function()
  it("answers each worktree's directory and the commit it has checked out", function()
    local stdout = z({
      "worktree /work/repo", "HEAD " .. SHA:upper(), "branch refs/heads/main", "",
      "worktree /work/repo/.git/lookout/worktrees/x-1", "HEAD " .. NOTES, "detached", "",
      "worktree /srv/bare.git", "bare", "",
    })
    eq({
      { dir = "/work/repo", head = SHA, prunable = false },
      { dir = "/work/repo/.git/lookout/worktrees/x-1", head = NOTES, prunable = false },
      { dir = "/srv/bare.git", prunable = false },
    }, value_of(gp().parse_worktrees(stdout)))
  end)

  it("answers prunable for a worktree git calls so, with or without a reason, and for no other", function()
    local stdout = z({
      "worktree /work/gone", "HEAD " .. SHA, "detached", "prunable gitdir file points to non-existent location", "",
      "worktree /work/bare-word", "HEAD " .. SHA, "detached", "prunable", "",
      "worktree /work/locked", "HEAD " .. SHA, "detached", "locked prunable one day", "",
    })
    eq({ true, true, false }, vim.tbl_map(function(e)
      return e.prunable
    end, value_of(gp().parse_worktrees(stdout))))
  end)

  it("answers an unborn worktree, whose HEAD git prints as all zeros, with no head", function()
    -- real git's `worktree list --porcelain -z` in a repository with no commit
    eq({ { dir = "/tmp/unborn", prunable = false } }, value_of(gp().parse_worktrees("worktree /tmp/unborn\0HEAD " .. ZERO .. "\0branch refs/heads/main\0\0")))
    eq({}, value_of(gp().parse_worktrees("")))
  end)

  it("refuses an attribute before the first worktree, and a HEAD that is not a full id", function()
    unexpected_detail(gp().parse_worktrees("HEAD " .. SHA .. "\0"), "worktree_list", "HEAD first")
    unexpected_detail(gp().parse_worktrees(z({ "worktree /a", "" , "branch refs/heads/x" })), "worktree_list", "attribute after the blank")
    unexpected_detail(gp().parse_worktrees(z({ "worktree /a", "HEAD abc", "" })), "worktree_list", "short HEAD")
  end)
end)

-- check-attr ------------------------------------------------------------------------------------------------

describe("git_parse.parse_generated", function()
  it("answers true for generated, false for not generated, and leaves unspecified paths out", function()
    local stdout = z({
      "gen.lua", "linguist-generated", "set",
      "lock.json", "linguist-generated", "unset",
      "off.js", "linguist-generated", "false",
      "src/app.lua", "linguist-generated", "unspecified",
    })
    eq({ ["gen.lua"] = true, ["lock.json"] = false, ["off.js"] = false }, value_of(gp().parse_generated(stdout)))
  end)

  it("refuses output that is not whole check-attr triples as check_attr's", function()
    local e = error_of(gp().parse_generated("gen.lua\0linguist-generated\0"), "a cut record", "local_failed")
    eq({ kind = "local_failed", op = "check_attr", detail = "output ends inside a record" }, e, "core/generated's refusal, unchanged")
  end)
end)

describe("git_parse.parse_worktree_state", function()
  it("answers a checkout clean only when status --porcelain prints nothing", function()
    eq("clean", value_of(gp().parse_worktree_state("")))
    for _, stdout in ipairs({ "?? new.txt\0", " M a.txt\0", "R  new\0old\0", "\n" }) do
      eq("changed", value_of(gp().parse_worktree_state(stdout)), vim.inspect(stdout))
    end
  end)

  it("answers ignored when every entry is a file git ignores, and changed as soon as one is not", function()
    eq("ignored", value_of(gp().parse_worktree_state("!! .env\0!! node_modules/\0")))
    eq("changed", value_of(gp().parse_worktree_state(" M a.txt\0!! .env\0")))
    eq("changed", value_of(gp().parse_worktree_state("?? new.txt\0!! .env\0")))
    eq("changed", value_of(gp().parse_worktree_state("R  b\0!! a\0")), "a file renamed from `!! a`")
  end)
end)

-- version ---------------------------------------------------------------------------------------------------

describe("git_parse.version", function()
  ---@param o lookout.ProcessOutput
  ---@return lookout.Result
  local function version(o)
    return gp().version(o, vim.version.parse)
  end

  it("answers the major.minor.patch git --version names as a vim.Version, in its vendor forms", function()
    for report, expected in pairs({
      ["git version 2.39.5\n"] = "2.39.5",
      ["git version 2.39.3 (Apple Git-146)\n"] = "2.39.3",
      ["git version 2.45.1.windows.1\n"] = "2.45.1",
      ["git version 2.40.0.rc1\n"] = "2.40.0",
      ["git version 10.0.12"] = "10.0.12",
    }) do
      eq(vim.version.parse(expected), value_of(version(out(0, report)), report), report)
    end
  end)

  it("refuses a report naming no major.minor.patch, or one with a leading zero, as version's unexpected output, quoting it", function()
    for _, report in ipairs({ "", "git version\n", "version 2.40.0\n", "git version two\n", "git version 2.40\n", " git version 2.40.0\n", "git version 2.040.0\n", "git version 02.40.0\n" }) do
      eq("unexpected git output: not git's version: " .. vim.inspect(report), unexpected_detail(version(out(0, report)), "version", vim.inspect(report)))
    end
  end)

  it("answers a failing exit as version's failure, carrying git's exit", function()
    eq({ kind = "local_failed", op = "version", detail = "git exited 3: fatal: broken" },
      error_of(version(out(3, "git version 2.40.0\n", "fatal: broken\n")), "exit 3", "local_failed"))
  end)
end)

-- exits -----------------------------------------------------------------------------------------------------

---The oracle for exit_detail: the same detail, with its characters counted and cut by Neovim's own strchars
---and strcharpart, which the functional core cannot call (INV-1).
---@param o lookout.ProcessOutput
---@return string
local function exit_detail_by_strchars(o)
  local text = require("lookout.core.text")
  local said = text.single_line(text.sanitize(o.stderr))
  if vim.fn.strchars(said) > 200 then
    said = vim.fn.strcharpart(said, 0, 199) .. "…"
  end
  local status = ("git exited %d"):format(o.code)
  return said == "" and status or (status .. ": " .. said)
end

describe("git_parse.exit_detail", function()
  it("names the exit status, and what git said on one cleaned line", function()
    eq("git exited 1", gp().exit_detail(out(1)))
    eq("git exited 128", gp().exit_detail(out(128, "ignored stdout", " \n\t")))
    eq("git exited 128: fatal: bad object deadbeef hint: run git fetch", gp().exit_detail(out(128, "", "fatal: bad object deadbeef\r\nhint:\trun git fetch\n")))
    eq("git exited 1: fatal: bad object", gp().exit_detail(out(1, "", "fatal:\0 bad\127 object\27")), "controls stripped")
  end)

  it("keeps at most 200 characters of what git said, counting characters, not bytes", function()
    local exactly = ("é"):rep(200)
    eq("git exited 2: " .. exactly, gp().exit_detail(out(2, "", exactly)))
    eq("git exited 2: " .. ("é"):rep(199) .. "…", gp().exit_detail(out(2, "", exactly .. "x")))
    eq("git exited 2: " .. ("x"):rep(199) .. "…", gp().exit_detail(out(2, "", ("x"):rep(500))))
  end)

  it("counts characters as Neovim's strchars does, for any bytes git could print", function()
    property(300, function(rand)
      local bytes = {}
      local wide = { "é", "€", "𝄞", "\204\129" } -- 2-, 3- and 4-byte characters, and a combining accent
      for i = 1, rand(0, 420) do
        local roll = rand(1, 10)
        if roll <= 5 then
          bytes[i] = string.char(rand(32, 126))
        elseif roll <= 7 then
          bytes[i] = wide[rand(1, #wide)]
        else
          bytes[i] = string.char(rand(0, 255)) -- controls, stray continuation bytes, cut sequences, F8..FF
        end
      end
      return out(rand(1, 255), "", table.concat(bytes))
    end, function(o)
      eq(exit_detail_by_strchars(o), gp().exit_detail(o))
    end)
  end)
end)

describe("git_parse.git_login", function()
  -- shell/git_spec.lua holds these sentences to what the real git prints
  local function login(sentence, url)
    return gp().git_login("remote: Invalid username or token.\nfatal: " .. sentence:format(url) .. "\n")
  end
  local USERNAME = "could not read Username for '%s': terminal prompts disabled"
  local PASSWORD = "could not read Password for '%s': terminal prompts disabled"
  local REFUSED = "Authentication failed for '%s'"

  it("names the host git had no login for, or was refused by", function()
    eq({ host = "github.com", state = "missing" }, login(USERNAME, "https://github.com"))
    eq({ host = "github.com", state = "missing" }, login(PASSWORD, "https://bob@github.com"))
    eq({ host = "github.com", state = "refused" }, login(REFUSED, "https://github.com/lookout/demo.git/"))
  end)

  it("takes the host alone: no user, password or port, in lower case", function()
    eq({ host = "ghe.example.com", state = "refused" }, login(REFUSED, "https://bob:p@ss@GHE.example.com:8443/o/r.git/"))
  end)

  it("is nil for any other failure, another scheme, and a URL naming no plain host", function()
    eq(nil, gp().git_login(""))
    eq(nil, gp().git_login("fatal: unable to access 'https://github.com/o/r/': Could not resolve host: github.com\n"))
    eq(nil, gp().git_login("git@github.com: Permission denied (publickey).\n"))
    eq(nil, login(USERNAME, "http://github.com"))
    eq(nil, login(REFUSED, "https://--upload-pack=x/o/r.git/"))
    eq(nil, login(REFUSED, "https://a b;c/o/r.git/"))
  end)
end)

describe("git_parse.on_success", function()
  it("parses the stdout of a run that exited 0, and answers nothing for any other exit", function()
    local decode = gp().on_success(gp().parse_lines)
    eq({ "a" }, value_of(decode(out(0, "a\n"))))
    eq(nil, decode(out(1, "a\n")))
    eq(nil, decode(out(128, "", "fatal")))
  end)
end)

describe("git_parse errors", function()
  it("builds lookout's git errors", function()
    eq({ ok = false, error = { kind = "local_failed", op = "show", detail = "why" } }, gp().local_failed("show", "why"))
    eq({ ok = false, error = { kind = "local_failed", op = "log", detail = "unexpected git output: what" } }, gp().unexpected("log", "what"))
    eq({ ok = false, error = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "why" } }, gp().fetch_failed("fetch", "why"))
    local login = { host = "github.com", state = "missing" }
    eq({ ok = false, error = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "why", git_login = login } }, gp().fetch_failed("fetch", "why", login))
    eq({ ok = false, error = { kind = "object_missing", sha = SHA } }, gp().object_missing(SHA))
  end)

  it("answers a timeout as the remote's fetch failure for a fetch, and op's local failure for any other command", function()
    eq({ ok = false, error = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "timed out after 300 ms" } }, gp().timed_out("fetch", "fetch", 300))
    eq({ ok = false, error = { kind = "local_failed", op = "show", detail = "timed out after 200 ms" } }, gp().timed_out("show", "local", 200))
  end)
end)
