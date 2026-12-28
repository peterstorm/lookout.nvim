-- core/gitcmd: the closed set of git commands lookout runs (AD-8 "Arguments", FR-070, NFR-011). Pure.
-- Every op parses its arguments into typed values and answers Result<{ argv, kind, writes }>:
--   argv    the arguments after `git`, starting with the global options every command carries
--           (--literal-pathspecs, --no-optional-locks); where `--` stands differs per op, and the
--           module header states it for each (checked below against the goldens);
--   kind    "fetch" for fetch (armed with fetch_ms), "local" for everything else (git_ms);
--   writes  the refs and worktree directories the command writes: refs only under refs/lookout/,
--           worktrees only under <common>/lookout/worktrees/.
-- A refusal is local_failed{op = "gitcmd.<op>"} whose detail names the argument, never a raise.
-- classify(argv) answers the op that builds exactly that argv, or nil.

local function gitcmd()
  return require("lookout.core.gitcmd")
end

local A = "0123456789abcdef0123456789abcdef01234567"
local B = "89abcdef0123456789abcdef0123456789abcdef"
local C = string.rep("ab", 32) -- SHA-256
local ZERO = string.rep("0", 40)
local COMMON = "/home/u/src/widgets/.git"
local DIR = COMMON .. "/lookout/worktrees/acme-widgets-7"
local G = { "--literal-pathspecs", "--no-optional-locks" }
-- log's format (CT-2 revision 2): per commit six NUL-terminated fields, sha, parents, commit time,
-- author, subject and body (%b: the message after the subject, "" when it has none).
local LOG_FORMAT = "--format=%H%x00%P%x00%ct%x00%an%x00%s%x00%b"

---G followed by `rest`.
local function golden(rest)
  return vim.list_extend(vim.list_slice(G, 1), rest)
end

local value_of = require("support.results").value_of

---Asserts `r` is local_failed{op = "gitcmd.<op>"} with a string detail; answers the detail.
local function refused(op, r, what)
  truthy(type(r) == "table" and r.ok == false, ("%s: expected a refusal, got %s"):format(what, vim.inspect(r)))
  eq("local_failed", r.error.kind, what)
  eq("gitcmd." .. op, r.error.op, what)
  eq("string", type(r.error.detail), what)
  return r.error.detail
end

---Calls op with `args` (an array with `n`), never letting it raise.
local function call(op, args)
  local ok, r = pcall(gitcmd()[op], unpack(args, 1, args.n or #args))
  truthy(ok, ("gitcmd.%s raised: %s"):format(op, tostring(r)))
  return r
end

local function pack(...)
  return { n = select("#", ...), ... }
end

-- Goldens --------------------------------------------------------------------------------------------

---@type { op: string, args: table, argv: string[], kind: string?, writes: string[]? }[]
local GOLDENS = {
  { op = "facts", args = pack("paths"), argv = { "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" } },
  { op = "facts", args = pack("head"), argv = { "symbolic-ref", "--quiet", "HEAD" } },
  { op = "facts", args = pack("remotes"), argv = { "config", "--null", "--get-regexp", "^remote\\..*\\.url$" } },
  { op = "facts", args = pack("remote_heads"), argv = { "for-each-ref", "--format=%(refname)%00%(symref)", "refs/remotes/*/HEAD" } },
  {
    op = "fetch",
    args = pack("origin", { { oid = A, ref = "refs/lookout/pr/7" }, { oid = B:upper(), ref = "refs/lookout/base/7" } }),
    argv = {
      "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance",
      "--", "origin", "+" .. A .. ":refs/lookout/pr/7", "+" .. B .. ":refs/lookout/base/7",
    },
    kind = "fetch",
    writes = { "refs/lookout/pr/7", "refs/lookout/base/7" },
  },
  {
    op = "fetch",
    args = pack("https://github.com/acme/widgets.git", { { oid = C, ref = "refs/lookout/commit/" .. C } }),
    argv = {
      "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance",
      "--", "https://github.com/acme/widgets.git", C .. ":refs/lookout/commit/" .. C,
    },
    kind = "fetch",
    writes = { "refs/lookout/commit/" .. C },
  },
  {
    op = "delete_ref",
    args = pack("refs/lookout/pr/7", A),
    argv = { "update-ref", "--no-deref", "-d", "refs/lookout/pr/7", A },
    writes = { "refs/lookout/pr/7" },
  },
  {
    op = "update_ref",
    args = pack("refs/lookout/reviewed/7", B, A),
    argv = { "update-ref", "--no-deref", "refs/lookout/reviewed/7", B, A },
    writes = { "refs/lookout/reviewed/7" },
  },
  {
    op = "update_ref",
    args = pack("refs/lookout/reviewed/7", B, nil),
    argv = { "update-ref", "--no-deref", "refs/lookout/reviewed/7", B, ZERO },
    writes = { "refs/lookout/reviewed/7" },
  },
  {
    op = "update_ref",
    args = pack("refs/lookout/last-look/main", C, nil),
    argv = { "update-ref", "--no-deref", "refs/lookout/last-look/main", C, string.rep("0", 64) },
    writes = { "refs/lookout/last-look/main" },
  },
  { op = "merge_base", args = pack(A, B), argv = { "merge-base", A, B } },
  {
    op = "diff",
    args = pack(A, B, { "lua/a.lua", ":(glob)*" }, 0),
    argv = {
      "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/",
      "--find-renames", "-U0", A, B, "--", "lua/a.lua", ":(glob)*",
    },
  },
  {
    op = "diff",
    args = pack(A, nil, {}, 3),
    argv = {
      "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/",
      "--find-renames", "-U3", A, "--",
    },
  },
  {
    op = "diff_files",
    args = pack(A, B),
    argv = {
      "diff", "--no-color", "--no-ext-diff", "--no-relative", "--raw", "--no-abbrev", "-z", "--find-renames",
      "--find-copies",
      A, B, "--",
    },
  },
  {
    op = "diff_files",
    args = pack(A, nil),
    argv = {
      "diff", "--no-color", "--no-ext-diff", "--no-relative", "--raw", "--no-abbrev", "-z", "--find-renames",
      "--find-copies",
      A, "--",
    },
  },
  { op = "show", args = pack(A, "src/a b.lua"), argv = { "show", "--no-textconv", A .. ":src/a b.lua" } },
  { op = "rev_list_count", args = pack(A, B), argv = { "rev-list", "--count", A .. ".." .. B, "--" } },
  { op = "is_ancestor", args = pack(A, B), argv = { "merge-base", "--is-ancestor", A, B } },
  {
    op = "log",
    args = pack(A .. ".." .. B, {}),
    argv = { "log", "--no-color", "--no-show-signature", "-z", LOG_FORMAT, A .. ".." .. B, "--" },
  },
  {
    op = "log",
    args = pack(B, { first_parent = true, max_count = 50 }),
    argv = {
      "log", "--no-color", "--no-show-signature", "-z", LOG_FORMAT, "--first-parent",
      "--max-count=50", B, "--",
    },
  },
  {
    op = "blame_line",
    args = pack(A, "lua/a.lua", 12, false),
    argv = { "blame", "--porcelain", "-L", "12,12", A, "--", "lua/a.lua" },
  },
  {
    op = "blame_line",
    args = pack(nil, "lua/a.lua", 3, true),
    argv = { "blame", "--porcelain", "-L", "3,3", "--contents", "-", "--", "lua/a.lua" },
  },
  {
    op = "check_attr",
    args = pack(A, { "package-lock.json", "gen/x.pb.go" }),
    argv = { "check-attr", "-z", "--source=" .. A, "linguist-generated", "--", "package-lock.json", "gen/x.pb.go" },
  },
  {
    op = "worktree_add",
    args = pack(COMMON, DIR, A),
    argv = { "worktree", "add", "--detach", "--quiet", "--", DIR, A },
    writes = { DIR },
  },
  { op = "worktree_remove", args = pack(COMMON, DIR), argv = { "worktree", "remove", "--", DIR }, writes = { DIR } },
  { op = "worktree_list", args = pack(), argv = { "worktree", "list", "--porcelain", "-z" } },
  {
    op = "off_refs",
    args = pack(A),
    argv = { "rev-list", "--max-count=1", A, "--not", "--branches", "--tags", "--remotes", "--exclude=refs/lookout/rescued/*", "--glob=refs/lookout/*", "--" },
  },
  {
    op = "status_porcelain",
    args = pack(COMMON, DIR),
    argv = { "-C", DIR, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching" },
    global_last = true, -- -C is a global option: it follows G and precedes the subcommand
  },
  { op = "hash_object_stdin", args = pack(), argv = { "hash-object", "--stdin" } },
  { op = "version", args = pack(), argv = { "--version" } },
  {
    op = "rev_parse",
    args = pack({ kind = "short", rev = "origin/main" }),
    argv = { "rev-parse", "--verify", "--quiet", "--end-of-options", "origin/main^{commit}" },
  },
  {
    op = "rev_parse",
    args = pack({ kind = "full", sha = A:upper() }),
    argv = { "rev-parse", "--verify", "--quiet", "--end-of-options", A .. "^{commit}" },
  },
  {
    op = "list_refs",
    args = pack("refs/lookout/"),
    argv = { "for-each-ref", "--format=%(objectname) %(refname)", "refs/lookout/" },
  },
  {
    op = "list_refs",
    args = pack("refs/lookout/pr/"),
    argv = { "for-each-ref", "--format=%(objectname) %(refname)", "refs/lookout/pr/" },
  },
}

describe("gitcmd goldens", function()
  it("builds each op's argv, kind and writes", function()
    for _, g in ipairs(GOLDENS) do
      local what = ("%s%s"):format(g.op, vim.inspect(g.args, { newline = "", indent = "" }))
      local cmd = value_of(call(g.op, g.args), what)
      eq(golden(g.argv), cmd.argv, what)
      eq(g.kind or "local", cmd.kind, what)
      eq(g.writes or {}, cmd.writes, what)
    end
  end)

  it("names exit 1 as an answer for exactly the questions git answers `no` to with it", function()
    local asks = {}
    for _, g in ipairs(GOLDENS) do
      local cmd = value_of(call(g.op, g.args), g.op)
      if vim.deep_equal({ 0, 1 }, cmd.answers) then
        asks[g.op == "facts" and "facts " .. g.args[1] or g.op] = true
      else
        eq({ 0 }, cmd.answers, g.op)
      end
    end
    eq({ ["facts head"] = true, ["facts remotes"] = true, is_ancestor = true, rev_parse = true }, asks)
  end)

  it("covers the whole closed op set", function()
    local seen = {}
    for _, g in ipairs(GOLDENS) do
      seen[g.op] = true
    end
    for _, op in ipairs({
      "facts", "fetch", "delete_ref", "update_ref", "merge_base", "diff", "diff_files", "show", "rev_list_count",
      "is_ancestor", "log", "blame_line", "check_attr", "worktree_add", "worktree_remove", "worktree_list",
      "off_refs", "status_porcelain", "hash_object_stdin", "rev_parse", "list_refs", "version",
    }) do
      truthy(seen[op], "no golden for " .. op)
      eq("function", type(gitcmd()[op]), op)
    end
  end)

  it("answers a new argv on every call, so a caller's edit cannot reach the next command", function()
    local first = value_of(gitcmd().facts("paths"), "facts")
    first.argv[3] = "--upload-pack=x"
    eq(golden(GOLDENS[1].argv), value_of(gitcmd().facts("paths"), "facts").argv)
  end)
end)

describe("gitcmd show", function()
  it("reads the blob with git show --no-textconv <rev>:<path>, so its run is counted and delayed as show; never cat-file", function()
    for _, file in ipairs({ "src/a b.lua", "lua/x.lua", "a:b.txt" }) do
      for _, rev in ipairs({ A, C }) do
        local argv = value_of(gitcmd().show(rev, file), "show").argv
        eq(golden({ "show", "--no-textconv", rev .. ":" .. file }), argv, file)
        eq("show", argv[#G + 1], "the subcommand a stand-in counts and delays by")
        eq("show", gitcmd().classify(argv), file)
      end
    end
    eq(nil, gitcmd().classify(golden({ "cat-file", "blob", A .. ":src/a.lua" })), "cat-file is no longer an op's argv")
    eq(nil, gitcmd().classify(golden({ "show", A .. ":src/a.lua" })), "show without --no-textconv may run a textconv filter")
  end)
end)

describe("gitcmd diff_files", function()
  it("prints raw records with full object ids, renames and copies found, so each names its blob (CT-2 rev 3)", function()
    for _, head in ipairs({ B, false }) do
      local argv = value_of(gitcmd().diff_files(A, head or nil), "diff_files").argv
      for _, option in ipairs({ "--raw", "--no-abbrev", "-z", "--find-renames", "--find-copies" }) do
        truthy(vim.tbl_contains(argv, option), option .. " missing from " .. vim.inspect(argv))
      end
      truthy(not vim.tbl_contains(argv, "--name-status"), "--name-status prints no object id: " .. vim.inspect(argv))
      eq("--", argv[#argv], "-- ends the revisions")
    end
  end)
end)

describe("gitcmd log", function()
  it("prints each commit's body as a sixth NUL-terminated field, after the subject", function()
    local argv = value_of(gitcmd().log(A .. ".." .. B, {}), "log").argv
    local formats = vim.tbl_filter(function(e)
      return vim.startswith(e, "--format=")
    end, argv)
    eq(1, #formats, vim.inspect(argv))
    eq({ "%H", "%P", "%ct", "%an", "%s", "%b" }, vim.split(formats[1]:sub(#"--format=" + 1), "%x00", { plain = true }))
    truthy(vim.tbl_contains(argv, "-z"), "-z ends each commit's last field, the body, with a NUL")
  end)
end)

-- Refusals --------------------------------------------------------------------------------------------

describe("gitcmd version", function()
  it("reads git's version with the global --version: a local command naming no repository, writing nothing", function()
    local cmd = value_of(call("version", pack()), "version")
    eq(golden({ "--version" }), cmd.argv)
    eq("local", cmd.kind)
    eq({}, cmd.writes)
    eq("version", gitcmd().classify(cmd.argv))
  end)

  it("classifies only that argv as version: no subcommand, no option beside it", function()
    for _, rest in ipairs({
      { "version" },
      { "version", "--build-options" },
      { "--version", "--build-options" },
      { "--version", "status" },
      { "-C", "/tmp", "--version" },
    }) do
      eq(nil, gitcmd().classify(golden(rest)), vim.inspect(rest))
    end
  end)
end)

describe("gitcmd refusals", function()
  it("refuses a ref outside refs/lookout/ as local_failed, never a raise", function()
    for _, ref in ipairs({ "refs/heads/main", "refs/tags/v1", "HEAD", "refs/lookout", "refs/lookout/", "refs/remotes/origin/main", "main" }) do
      refused("update_ref", call("update_ref", pack(ref, A, nil)), "update_ref " .. ref)
      refused("delete_ref", call("delete_ref", pack(ref, A)), "delete_ref " .. ref)
      refused("fetch", call("fetch", pack("origin", { { oid = A, ref = ref } })), "fetch " .. ref)
    end
    for _, prefix in ipairs({ "refs/heads/", "refs/", "", "refs/lookout//", "refs/lookout/../heads/" }) do
      refused("list_refs", call("list_refs", pack(prefix)), "list_refs " .. prefix)
    end
  end)

  it("names the refused argument in the detail", function()
    local detail = refused("update_ref", call("update_ref", pack("refs/heads/main", A, nil)), "update_ref")
    truthy(detail:find("refs/heads/main", 1, true), detail)
    truthy(detail:find("ref", 1, true) == 1, detail)
    detail = refused("fetch", call("fetch", pack("origin", { { oid = A, ref = "refs/lookout/a" }, { oid = "nope", ref = "refs/lookout/b" } })), "fetch")
    truthy(detail:find("nope", 1, true), detail)
  end)

  it("refuses a worktree directory outside <common>/lookout/worktrees/", function()
    for _, dir in ipairs({
      "/tmp/x",
      COMMON,
      COMMON .. "/lookout/worktrees",
      COMMON .. "/lookout/worktrees/",
      COMMON .. "/lookout/worktrees/a/b",
      COMMON .. "/lookout/worktrees/..",
      COMMON .. "/lookout/worktrees/.hidden",
      COMMON .. "/lookout/worktrees/-x",
      COMMON .. "/lookout/worktrees/a\nb",
      COMMON .. "/lookout/worktrees/../../hooks",
      "/home/u/src/other/.git/lookout/worktrees/acme-widgets-7",
      "/home/u/src/widgets",
      "lookout/worktrees/x",
      42,
    }) do
      local what = vim.inspect(dir)
      refused("worktree_add", call("worktree_add", pack(COMMON, dir, A)), "worktree_add " .. what)
      refused("worktree_remove", call("worktree_remove", pack(COMMON, dir)), "worktree_remove " .. what)
      refused("status_porcelain", call("status_porcelain", pack(COMMON, dir)), "status_porcelain " .. what)
    end
  end)

  it("refuses a common directory that is not absolute and normalized", function()
    for _, common in ipairs({ "rel/.git", "/a/../b/.git", "/a/./.git", "/a//.git", "/a/.git/", "", "/a\0/.git" }) do
      local dir = common .. "/lookout/worktrees/k-1"
      refused("worktree_add", call("worktree_add", pack(common, dir, A)), "common " .. vim.inspect(common))
    end
  end)

  it("refuses option-like and malformed values instead of passing them to git", function()
    local cases = {
      { "fetch", pack("--upload-pack=touch /tmp/pwned", { { oid = A, ref = "refs/lookout/pr/1" } }) },
      { "fetch", pack("-oProxyCommand=x", { { oid = A, ref = "refs/lookout/pr/1" } }) },
      { "fetch", pack("ext::sh -c touch% /tmp/pwned", { { oid = A, ref = "refs/lookout/pr/1" } }) },
      { "fetch", pack("http://github.com/acme/widgets.git", { { oid = A, ref = "refs/lookout/pr/1" } }) },
      { "fetch", pack("origin", {}) },
      { "fetch", pack("origin", { oid = A, ref = "refs/lookout/pr/1" }) },
      { "fetch", pack("origin", { { oid = "-" .. A:sub(2), ref = "refs/lookout/pr/1" } }) },
      { "merge_base", pack("-" .. A:sub(2), B) },
      { "merge_base", pack(A:sub(1, 12), B) },
      { "diff", pack(A, B, { "--output=/tmp/x" }, 0) },
      { "diff", pack(A, B, { "a/../../etc/passwd" }, 0) },
      { "diff", pack(A, B, {}, 1) },
      { "diff", pack(A, B, "lua/a.lua", 0) },
      { "show", pack(A, "/etc/passwd") },
      { "show", pack(A, "-p") },
      { "blame_line", pack(A, "a.lua", 0, false) },
      { "blame_line", pack(A, "a.lua", 1.5, false) },
      { "blame_line", pack(A, "a.lua", 1, "yes") },
      { "check_attr", pack(A, {}) },
      { "check_attr", pack(A, { "-a" }) },
      { "log", pack(A .. "..." .. B, {}) },
      { "log", pack("--all", {}) },
      { "log", pack(A, { max_count = 0 }) },
      { "log", pack(A, { first_parent = "yes" }) },
      { "log", pack(A, "--all") },
      { "rev_parse", pack({ kind = "short", rev = "--output=/tmp/x" }) },
      { "rev_parse", pack({ kind = "short", rev = "a..b" }) },
      { "rev_parse", pack({ kind = "full", sha = "abc" }) },
      { "rev_parse", pack({ kind = "tag", rev = "v1" }) },
      { "rev_parse", pack("HEAD") },
      { "facts", pack("everything") },
      { "facts", pack(nil) },
      { "update_ref", pack("refs/lookout/x", A, "-d") },
    }
    for _, c in ipairs(cases) do
      refused(c[1], call(c[1], c[2]), ("%s%s"):format(c[1], vim.inspect(c[2], { newline = "", indent = "" })))
    end
  end)

  -- LuaJIT's # answers any border of a holed table, and ipairs stops at the first hole: a list parser
  -- that trusted either would run git on a prefix of the caller's list. Each table below has a hole
  -- (or a stray key) that a count-equals-# check misses, because # lands on the far border.
  it("refuses a list argument whose keys are not exactly 1..n, never truncating it at a hole", function()
    ---Eight paths with [2] removed and one stray key added.
    local function holed(key)
      local t = { "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8" }
      t[2], t[key] = nil, "f0"
      return t
    end
    local paths = {
      { "a.lua", nil, "c.lua", "d.lua", x = 1 },
      holed(0),
      holed("tail"),
      { "a.lua", "b.lua", [4] = "d.lua" },
      { "a.lua", [1.5] = "b.lua" },
      { "a.lua", n = 1 },
    }
    for _, p in ipairs(paths) do
      local what = vim.inspect(p, { newline = "", indent = "" })
      truthy(refused("diff", call("diff", pack(A, B, p, 0)), "diff " .. what):find("paths: not a list", 1, true), what)
      truthy(refused("check_attr", call("check_attr", pack(A, p)), "check_attr " .. what):find("paths: not a list", 1, true), what)
    end
    local spec = { oid = A, ref = "refs/lookout/pr/1" }
    local specs = { spec, nil, { oid = B, ref = "refs/lookout/pr/3" }, { oid = B, ref = "refs/heads/main" }, x = 1 }
    truthy(refused("fetch", call("fetch", pack("origin", specs)), "fetch holed"):find("specs: not a list", 1, true))
    local argv = golden({ "check-attr", "-z", "--source=" .. A, "linguist-generated", "--", "a.lua", "b.lua" })
    eq("check_attr", gitcmd().classify(argv))
    argv[#argv - 1], argv.x = nil, 1
    eq(nil, gitcmd().classify(argv), "classify of a holed argv")
  end)
end)

-- FR-071: which fetched refs may move ---------------------------------------------------------------

---A ref a force-push can move non-fast-forward: the PR's head or base.
local function movable(ref)
  return ref:find("^refs/lookout/pr/") ~= nil or ref:find("^refs/lookout/base/") ~= nil
end

describe("gitcmd fetch refspecs (FR-071)", function()
  local HEAD = { "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance", "--", "origin" }

  local function fetch_argv(refspecs)
    return golden(vim.list_extend(vim.list_slice(HEAD), refspecs))
  end

  it("FR-071: forces refs/lookout/pr|base/<n>, which a force-push moves, and fetches refs/lookout/commit/<oid> unforced as <oid>:refs/lookout/commit/<oid>", function()
    local cmd = value_of(call("fetch", pack("origin", {
      { oid = A, ref = "refs/lookout/pr/7" },
      { oid = B, ref = "refs/lookout/base/7" },
      { oid = C, ref = "refs/lookout/commit/" .. C },
    })), "fetch")
    eq(fetch_argv({ "+" .. A .. ":refs/lookout/pr/7", "+" .. B .. ":refs/lookout/base/7", C .. ":refs/lookout/commit/" .. C }), cmd.argv)
  end)

  it("FR-071: fetches any other ref under refs/lookout/ unforced: only a PR's head and base may move", function()
    local cmd = value_of(call("fetch", pack("origin", { { oid = A, ref = "refs/lookout/reviewed/7" }, { oid = B, ref = "refs/lookout/prx/7" } })), "fetch")
    eq(fetch_argv({ A .. ":refs/lookout/reviewed/7", B .. ":refs/lookout/prx/7" }), cmd.argv)
  end)

  it("FR-071: refuses a commit ref not named by its own oid, naming the ref", function()
    for _, ref in ipairs({ "refs/lookout/commit/" .. B, "refs/lookout/commit/" .. A:upper(), "refs/lookout/commit/" .. A .. "/x" }) do
      local detail = refused("fetch", call("fetch", pack("origin", { { oid = A, ref = ref } })), "fetch " .. ref)
      truthy(detail:find(ref, 1, true), detail)
    end
    value_of(call("fetch", pack("origin", { { oid = A:upper(), ref = "refs/lookout/commit/" .. A } })), "an upper-case oid names its lower-case ref")
  end)

  it("FR-071: classify answers fetch only for the refspecs fetch builds: a forced commit or an unforced PR head is none", function()
    eq("fetch", gitcmd().classify(fetch_argv({ "+" .. A .. ":refs/lookout/pr/7", C .. ":refs/lookout/commit/" .. C })))
    eq(nil, gitcmd().classify(fetch_argv({ "+" .. C .. ":refs/lookout/commit/" .. C })), "a forced commit refspec")
    eq(nil, gitcmd().classify(fetch_argv({ A .. ":refs/lookout/pr/7" })), "an unforced PR head refspec")
    eq(nil, gitcmd().classify(fetch_argv({ "+" .. A .. ":refs/lookout/commit/" .. B })), "a commit ref named by another oid")
  end)
end)

-- Generators ------------------------------------------------------------------------------------------

-- Hostile pieces: options, traversal, controls, ref-name metacharacters, hex, prefixes, git's own
-- dangerous options.
local PIECES = {
  "a", "Z", "0", "f", "_", "-", "--", "-rf", ".", "..", "/", "//", " ", "\0", "\n", "\t", "\27", "\127",
  "\194\133", "é", "~", "^", ":", "@{", "*", "?", "[", "\\", ".lock", "+", "refs/lookout/", "refs/heads/",
  "main", "--upload-pack=x", "-c", "core.sshCommand=x", "--exec=x", "--output=x", "-oProxyCommand=x",
  "ext::", "https://", ".git", "/lookout/worktrees/", COMMON, A:sub(1, 20), A:sub(21), "^{commit}",
}

local function hostile_string(rand)
  local parts = {}
  for i = 1, rand(0, 6) do
    parts[i] = PIECES[rand(1, #PIECES)]
  end
  local s = table.concat(parts)
  return rand(1, 3) == 1 and ("-" .. s) or s
end

local HEX = "0123456789abcdefABCDEF"

local function sha(rand)
  local out = {}
  for i = 1, (rand(1, 2) == 1 and 40 or 64) do
    local k = rand(1, #HEX)
    out[i] = HEX:sub(k, k)
  end
  return table.concat(out)
end

local NAME = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-."

local function name(rand)
  local out = {}
  for i = 1, rand(1, 8) do
    local k = rand(1, #NAME)
    out[i] = NAME:sub(k, k)
  end
  local s = table.concat(out):gsub("%.%.+", ".")
  if s:find("^[-.]") then
    s = "x" .. s
  end
  if s:find("%.$") or s:find("%.lock$") then
    s = s .. "x"
  end
  return s
end

local function ref(rand)
  local segs = { "refs", "lookout" }
  for _ = 1, rand(1, 3) do
    segs[#segs + 1] = name(rand)
  end
  return table.concat(segs, "/")
end

local function repo_path(rand)
  local segs = {}
  for i = 1, rand(1, 4) do
    segs[i] = name(rand)
  end
  return table.concat(segs, "/")
end

local function list(rand, min, max, gen)
  local out = {}
  for i = 1, rand(min, max) do
    out[i] = gen(rand)
  end
  return out
end

local function remote(rand)
  if rand(1, 2) == 1 then
    return name(rand)
  end
  return ("https://%s.example/%s/%s.git"):format(name(rand):gsub("[_.]", "h"), name(rand), name(rand))
end

local function common(rand)
  return "/" .. table.concat(list(rand, 1, 3, name), "/") .. "/.git"
end

---Per argument type: a valid value (`valid`) and a hostile value of the same shape (`hostile`), each
---built with the arguments before it (`prev`), so a worktree directory can follow its common directory.
---@type table<string, { valid: fun(rand, prev): any, hostile: fun(rand, prev): any }>
local TYPES = {
  part = {
    valid = function(rand)
      return ({ "paths", "head", "remotes", "remote_heads" })[rand(1, 4)]
    end,
    hostile = hostile_string,
  },
  remote = { valid = remote, hostile = hostile_string },
  specs = {
    valid = function(rand)
      return list(rand, 1, 3, function()
        local oid = sha(rand)
        local kind = rand(1, 4)
        if kind == 1 then
          return { oid = oid, ref = "refs/lookout/pr/" .. rand(1, 9999) }
        elseif kind == 2 then
          return { oid = oid, ref = "refs/lookout/base/" .. rand(1, 9999) }
        elseif kind == 3 then
          return { oid = oid, ref = "refs/lookout/commit/" .. oid:lower() }
        end
        return { oid = oid, ref = ref(rand) }
      end)
    end,
    hostile = function(rand)
      return { { oid = rand(1, 2) == 1 and sha(rand) or hostile_string(rand), ref = hostile_string(rand) } }
    end,
  },
  ref = { valid = ref, hostile = hostile_string },
  sha = { valid = sha, hostile = hostile_string },
  ["sha?"] = {
    valid = function(rand)
      return rand(1, 3) > 1 and sha(rand) or nil
    end,
    hostile = hostile_string,
  },
  paths = {
    valid = function(rand)
      return list(rand, 0, 3, repo_path)
    end,
    hostile = function(rand)
      return { repo_path(rand), hostile_string(rand) }
    end,
  },
  ["paths+"] = {
    valid = function(rand)
      return list(rand, 1, 3, repo_path)
    end,
    hostile = function(rand)
      return { hostile_string(rand) }
    end,
  },
  path = { valid = repo_path, hostile = hostile_string },
  context = {
    valid = function(rand)
      return rand(1, 2) == 1 and 0 or 3
    end,
    hostile = function(rand)
      return rand(-3, 10)
    end,
  },
  range = {
    valid = function(rand)
      return rand(1, 2) == 1 and sha(rand) or (sha(rand) .. ".." .. sha(rand))
    end,
    hostile = function(rand)
      return rand(1, 2) == 1 and hostile_string(rand) or (sha(rand) .. ".." .. hostile_string(rand))
    end,
  },
  log_opts = {
    valid = function(rand)
      return { first_parent = rand(1, 2) == 1 or nil, max_count = rand(1, 2) == 1 and rand(1, 500) or nil }
    end,
    hostile = function(rand)
      return { first_parent = hostile_string(rand), max_count = hostile_string(rand) }
    end,
  },
  line = {
    valid = function(rand)
      return rand(1, 100000)
    end,
    hostile = function(rand)
      return rand(-5, 0)
    end,
  },
  boolean = {
    valid = function(rand)
      return rand(1, 2) == 1
    end,
    hostile = hostile_string,
  },
  common = { valid = common, hostile = hostile_string },
  dir = {
    valid = function(rand, prev)
      return prev[1] .. "/lookout/worktrees/" .. name(rand)
    end,
    hostile = function(rand, prev)
      return (type(prev[1]) == "string" and prev[1] or COMMON) .. "/lookout/worktrees/" .. hostile_string(rand)
    end,
  },
  rev = {
    valid = function(rand)
      if rand(1, 2) == 1 then
        return { kind = "full", sha = sha(rand) }
      end
      return { kind = "short", rev = repo_path(rand) }
    end,
    hostile = function(rand)
      return { kind = "short", rev = hostile_string(rand) }
    end,
  },
  prefix = {
    valid = function(rand)
      return rand(1, 3) == 1 and "refs/lookout/" or (ref(rand) .. (rand(1, 2) == 1 and "/" or ""))
    end,
    hostile = hostile_string,
  },
}

---Every op and the types of its arguments, in order.
local OPS = {
  { "facts", { "part" } },
  { "fetch", { "remote", "specs" } },
  { "delete_ref", { "ref", "sha" } },
  { "update_ref", { "ref", "sha", "sha?" } },
  { "merge_base", { "sha", "sha" } },
  { "diff", { "sha", "sha?", "paths", "context" } },
  { "diff_files", { "sha", "sha?" } },
  { "show", { "sha", "path" } },
  { "rev_list_count", { "sha", "sha" } },
  { "is_ancestor", { "sha", "sha" } },
  { "log", { "range", "log_opts" } },
  { "blame_line", { "sha?", "path", "line", "boolean" } },
  { "check_attr", { "sha", "paths+" } },
  { "worktree_add", { "common", "dir", "sha" } },
  { "worktree_remove", { "common", "dir" } },
  { "worktree_list", {} },
  { "off_refs", { "sha" } },
  { "status_porcelain", { "common", "dir" } },
  { "hash_object_stdin", {} },
  { "rev_parse", { "rev" } },
  { "list_refs", { "prefix" } },
  { "version", {} },
}

---One op with its arguments; each argument hostile with probability `p_hostile`.
local function case(rand, p_hostile)
  local op = OPS[rand(1, #OPS)]
  local args = { n = #op[2] }
  for i, t in ipairs(op[2]) do
    local hostile = rand() < p_hostile
    args[i] = (hostile and TYPES[t].hostile or TYPES[t].valid)(rand, args)
  end
  return { op = op[1], args = args }
end

-- The option vocabulary: every argv element gitcmd emits that starts with "-". Anything else starting
-- with "-" would be a parsed value read as an option.
local OPTIONS = {}
for _, o in ipairs({
  "--literal-pathspecs", "--no-optional-locks", "--path-format=absolute", "--show-toplevel", "--git-common-dir",
  "--quiet", "--null", "--get-regexp", "--format=%(refname)%00%(symref)", "--no-tags", "--no-write-fetch-head",
  "--no-recurse-submodules", "--no-auto-maintenance", "--", "--no-deref", "-d", "--is-ancestor", "--no-color",
  "--no-ext-diff", "--no-textconv", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/", "--find-renames",
  "--find-copies", "--raw", "--no-abbrev", "-z", "--count", "--no-show-signature",
  LOG_FORMAT, "--first-parent", "--porcelain", "-L", "--contents", "-", "--detach",
  "-C", "--porcelain=v1", "--untracked-files=all", "--ignored=matching", "--stdin", "--verify", "--end-of-options",
  "--format=%(objectname) %(refname)", "--version", "--not", "--branches", "--tags", "--remotes", "--glob=refs/lookout/*",
  "--exclude=refs/lookout/rescued/*",
}) do
  OPTIONS[o] = true
end

local function is_option(s)
  return OPTIONS[s] or s:find("^%-U[03]$") or s:find("^%-%-max%-count=[1-9]%d*$") or s:find("^%-%-source=%x+$")
end

describe("gitcmd argv safety", function()
  it("property: no argv element from parsed input starts with - (each one starting with - is gitcmd's own option)", function()
    property(600, function(rand)
      return case(rand, 0.3)
    end, function(c)
      local r = call(c.op, c.args)
      if not r.ok then
        refused(c.op, r, c.op)
        return
      end
      for i, a in ipairs(r.value.argv) do
        eq("string", type(a), ("%s argv[%d]"):format(c.op, i))
        if a:sub(1, 1) == "-" then
          truthy(is_option(a), ("%s: argv[%d] %q starts with - and is not gitcmd's option"):format(c.op, i, a))
        end
      end
    end)
  end)

  it("property: every path diff, blame_line and check_attr take follows --, and no element after -- starts with -", function()
    property(300, function(rand)
      return case(rand, 0)
    end, function(c)
      local argv = value_of(call(c.op, c.args), c.op).argv
      local dashdash
      for i, a in ipairs(argv) do
        if a == "--" then
          dashdash = dashdash or i
        end
      end
      for i = (dashdash or #argv) + 1, #argv do
        truthy(argv[i]:sub(1, 1) ~= "-", ("%s: %q follows --"):format(c.op, argv[i]))
      end
      local paths = c.op == "diff" and c.args[3] or c.op == "check_attr" and c.args[2] or c.op == "blame_line" and { c.args[2] } or {}
      for _, p in ipairs(paths) do
        local at
        for i, a in ipairs(argv) do
          at = at or (a == p and i or nil)
        end
        truthy(at and dashdash and at > dashdash, ("%s: path %q is not after --"):format(c.op, p))
      end
    end)
  end)

  it("property: fetch puts -- before the remote and every refspec, forces only a movable ref's, and writes exactly the refspecs' refs", function()
    property(300, function(rand)
      return { remote = remote(rand), specs = TYPES.specs.valid(rand) }
    end, function(c)
      local cmd = value_of(gitcmd().fetch(c.remote, c.specs), "fetch")
      local argv = cmd.argv
      local tail = #argv - #c.specs
      eq("--", argv[tail - 1], "-- right before the remote")
      eq(c.remote, argv[tail])
      for k, s in ipairs(c.specs) do
        eq((movable(s.ref) and "+" or "") .. s.oid:lower() .. ":" .. s.ref, argv[tail + k])
      end
      for i = 1, tail - 2 do
        truthy(argv[i] ~= "--" and is_option(argv[i]) or argv[i] == "fetch", ("fetch: %q before --"):format(argv[i]))
      end
      eq("fetch", cmd.kind)
      eq(vim.tbl_map(function(s)
        return s.ref
      end, c.specs), cmd.writes)
    end)
  end)

  it("property: writes name only refs under refs/lookout/ and worktrees under <common>/lookout/worktrees/", function()
    property(400, function(rand)
      return case(rand, 0.3)
    end, function(c)
      local r = call(c.op, c.args)
      if not r.ok then
        return
      end
      for _, w in ipairs(r.value.writes) do
        if c.op == "worktree_add" or c.op == "worktree_remove" then
          local name = w:sub(#c.args[1] + 1):match("^/lookout/worktrees/([^/]+)$")
          truthy(vim.startswith(w, c.args[1] .. "/lookout/worktrees/") and name and not name:find("^[-.]"), w)
        else
          truthy(vim.startswith(w, "refs/lookout/") and #w > #"refs/lookout/", w)
        end
      end
      local writers = { fetch = true, delete_ref = true, update_ref = true, worktree_add = true, worktree_remove = true }
      if not writers[c.op] then
        eq({}, r.value.writes, c.op .. " writes nothing")
      end
    end)
  end)
end)

-- The header's `--` statement ------------------------------------------------------------------------------

-- The module header states, per op, where `--` stands: under "`--` stands, per op:", one entry per
-- placement at 13 spaces of indent ("<placement>[, <why>]: <op>, <op>"), its op list continuing on
-- deeper-indented lines. Each placement is checked against every golden of the ops listed under it.

local HEADER_BLOCK = "`--` stands, per op:"
local ENTRY_INDENT = 13

---The leading comment lines of core/gitcmd's source.
---@return string[]
local function module_header()
  local lines = {}
  for line in io.lines(debug.getinfo(gitcmd().facts, "S").source:sub(2)) do
    if not line:find("^%-%-") then
      break
    end
    lines[#lines + 1] = line
  end
  return lines
end

---The header's `--` entries: { placement, ops } in order, the placement being the entry's text up to
---its first comma.
---@return { placement: string, ops: string[] }[]
local function stated_entries()
  local header, entries, start = module_header(), {}, nil
  for i, line in ipairs(header) do
    start = start or (line:find(HEADER_BLOCK, 1, true) and i)
  end
  for i = (start or #header) + 1, #header do
    local indent, text = header[i]:match("^%-%-( +)(.*)$")
    if not indent or #indent < ENTRY_INDENT then
      break
    end
    local ops = text
    if #indent == ENTRY_INDENT then
      local label
      label, ops = text:match("^(.*):%s+(.-)$")
      entries[#entries + 1] = { placement = (label or text):match("^[^,]*"), ops = {} }
    end
    for op in (ops or ""):gmatch("[%w_]+") do
      table.insert(entries[#entries].ops, op)
    end
  end
  return entries
end

local PATH_ARG = { diff = 3, blame_line = 2, check_attr = 2 }

---What follows the only `--` of `argv`, or nil when it has none; fails the test on a second `--`.
---@param argv string[]
---@return string[]?
local function after_dashdash(argv)
  local at
  for i, a in ipairs(argv) do
    if a == "--" then
      truthy(not at, "two -- in " .. vim.inspect(argv))
      at = i
    end
  end
  return at and vim.list_slice(argv, at + 1) or nil
end

---Per placement the header may state: whether golden `g` (argv without the global options) holds it.
---@type table<string, fun(g: table): boolean>
local PLACEMENTS = {
  ["before the paths"] = function(g)
    local paths = PATH_ARG[g.op] and g.args[PATH_ARG[g.op]]
    return paths ~= nil and vim.deep_equal(after_dashdash(g.argv), type(paths) == "table" and paths or { paths })
  end,
  ["before the remote and refspecs"] = function(g)
    local tail = after_dashdash(g.argv)
    return tail ~= nil and tail[1] == g.args[1] and #tail == 1 + #g.args[2]
  end,
  ["before the directory and oid"] = function(g)
    return vim.deep_equal(after_dashdash(g.argv), { g.args[2], g.args[3] })
  end,
  ["last"] = function(g)
    return vim.deep_equal(after_dashdash(g.argv), {})
  end,
  ["nowhere"] = function(g)
    return after_dashdash(g.argv) == nil
  end,
}

describe("gitcmd header", function()
  it("states where -- stands for every op of the closed set, and every golden puts it there", function()
    local closed, placement_of = {}, {}
    for _, op in ipairs(OPS) do
      closed[op[1]] = true
    end
    for _, entry in ipairs(stated_entries()) do
      truthy(PLACEMENTS[entry.placement], ("the header states an unknown -- placement %q"):format(entry.placement))
      for _, op in ipairs(entry.ops) do
        truthy(closed[op], ("the header's -- placements list %q, not an op"):format(op))
        truthy(not placement_of[op], ("the header states two -- placements for %s"):format(op))
        placement_of[op] = entry.placement
      end
    end
    for _, op in ipairs(OPS) do
      truthy(placement_of[op[1]], ("the header states no -- placement for %s"):format(op[1]))
    end
    for _, g in ipairs(GOLDENS) do
      local placement = placement_of[g.op]
      truthy(PLACEMENTS[placement](g), ("%s: -- is not %s in %s"):format(g.op, placement, vim.inspect(g.argv)))
    end
  end)
end)

-- Lists whose keys are not exactly 1..n -----------------------------------------------------------------

---Breaks `t` (a list of at least two elements) so its keys are no longer exactly 1..#t: one to three
---of a hole before the last element, a [0], a string key, a key past a gap after the end, a fractional
---key. Each stray value is `filler`, a value the list's own parser accepts.
local function unlist(rand, t, filler)
  local k = #t
  local breaks = {
    function()
      t[rand(1, k - 1)] = nil
    end,
    function()
      t[0] = filler
    end,
    function()
      t.x = filler
    end,
    function()
      t[k + 1 + rand(1, 3)] = filler
    end,
    function()
      t[rand(1, k) + 0.5] = filler
    end,
  }
  for _ = 1, rand(1, 3) do
    breaks[rand(1, #breaks)]()
  end
  return t
end

-- The list-taking ops: the argument a list goes in, its name, and its valid generator.
local LIST_OPS = {
  { op = "diff", name = "paths", at = 3, gen = repo_path },
  { op = "check_attr", name = "paths", at = 2, gen = repo_path },
  { op = "fetch", name = "specs", at = 2, gen = function(rand)
    return { oid = sha(rand), ref = ref(rand) }
  end },
}

describe("gitcmd list arguments", function()
  it("property: a list argument whose keys are not exactly 1..n is refused, never truncated", function()
    property(400, function(rand)
      local which = LIST_OPS[rand(1, #LIST_OPS)]
      local c = case(rand, 0)
      while c.op ~= which.op do
        c = case(rand, 0)
      end
      local items = list(rand, 2, 6, which.gen)
      c.args[which.at] = unlist(rand, items, which.gen(rand))
      c.name = which.name
      return c
    end, function(c)
      local detail = refused(c.op, call(c.op, c.args), c.op)
      truthy(detail:find(c.name .. ": not a list", 1, true), detail)
    end)
  end)

  it("property: classify answers nil for a built argv whose keys are not exactly 1..n", function()
    property(300, function(rand)
      local c = case(rand, 0)
      local argv = value_of(call(c.op, c.args), c.op).argv
      return { argv = unlist(rand, argv, argv[#argv]) }
    end, function(c)
      eq(nil, gitcmd().classify(c.argv), vim.inspect(c.argv))
    end)
  end)
end)

-- Never raises -----------------------------------------------------------------------------------------

local GARBAGE = {
  function()
    return nil
  end,
  function()
    return true
  end,
  function(rand)
    return ({ 0, -1, 1.5, math.huge, -math.huge, 0 / 0, 2 ^ 53 })[rand(1, 7)]
  end,
  function(rand)
    return hostile_string(rand)
  end,
  function()
    return {}
  end,
  function(rand)
    return { hostile_string(rand), 3, {} }
  end,
  function(rand)
    return { kind = ({ "full", "short", "x" })[rand(1, 3)], sha = rand(1, 2) == 1 and {} or nil, rev = 1 }
  end,
  function()
    return { { oid = 1, ref = {} } }
  end,
  function()
    return { first_parent = {}, max_count = 0 / 0 }
  end,
  function()
    return print
  end,
}

describe("gitcmd never raises", function()
  it("property: any value of any type in any argument answers ok or local_failed{op = gitcmd.<op>}", function()
    property(600, function(rand)
      local op = OPS[rand(1, #OPS)]
      local args = { n = math.max(#op[2], rand(0, 5)) }
      for i = 1, args.n do
        args[i] = GARBAGE[rand(1, #GARBAGE)](rand)
      end
      return { op = op[1], args = args }
    end, function(c)
      local r = call(c.op, c.args)
      truthy(type(r) == "table" and type(r.ok) == "boolean", c.op .. " answered no Result")
      if not r.ok then
        refused(c.op, r, c.op)
      end
    end)
  end)
end)

-- classify ---------------------------------------------------------------------------------------------

local FORBIDDEN = { "checkout", "switch", "reset", "stash", "branch", "tag", "commit", "merge", "rebase", "push", "gc" }

describe("gitcmd.classify", function()
  it("recognizes every golden argv as its op", function()
    for _, g in ipairs(GOLDENS) do
      eq(g.op, gitcmd().classify(golden(g.argv)), vim.inspect(g.argv))
    end
  end)

  it("property: every argv an op builds classifies as that op", function()
    property(400, function(rand)
      return case(rand, 0)
    end, function(c)
      local cmd = value_of(call(c.op, c.args), c.op)
      eq(c.op, gitcmd().classify(cmd.argv), vim.inspect(cmd.argv))
    end)
  end)

  it("recognizes no command that writes outside refs/lookout/ or the private worktrees", function()
    local cases = {
      { "checkout", A },
      { "reset", "--hard", A },
      { "update-ref", "--no-deref", "refs/heads/main", A, ZERO },
      { "update-ref", "--no-deref", "-d", "refs/heads/main", A },
      { "update-ref", "refs/lookout/x", A, ZERO },
      { "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance", "--", "origin", "+" .. A .. ":refs/heads/main" },
      { "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance", "origin", "+" .. A .. ":refs/lookout/pr/1" },
      { "worktree", "add", "--detach", "--quiet", "--", "/tmp/x", A },
      { "worktree", "remove", "--force", "--", DIR },
      { "worktree", "remove", "--", "/home/u/src/widgets" },
      { "-C", "/home/u/src/widgets", "status", "--porcelain=v1", "-z", "--untracked-files=all" },
      { "cat-file", "blob", A .. ":../x" },
      { "show", "--no-textconv", A .. ":../x" },
      { "show", "--textconv", A .. ":src/a.lua" },
      { "diff", "--output=/tmp/x", A },
    }
    for _, word in ipairs(FORBIDDEN) do
      cases[#cases + 1] = { word }
      cases[#cases + 1] = { word, A }
    end
    for _, rest in ipairs(cases) do
      eq(nil, gitcmd().classify(golden(rest)), vim.inspect(rest))
    end
  end)

  it("property: an option gitcmd never emits, inserted anywhere in a built argv, is not recognized", function()
    local INSERTS = { "-c", "--upload-pack=x", "--exec=x", "--force", "-f", "--hard", "--output=x", "-o", "-p", "--all", "-D" }
    property(400, function(rand)
      local c = case(rand, 0)
      c.insert = INSERTS[rand(1, #INSERTS)]
      c.at = rand()
      return c
    end, function(c)
      local argv = value_of(call(c.op, c.args), c.op).argv
      table.insert(argv, math.floor(c.at * #argv) + 1, c.insert)
      eq(nil, gitcmd().classify(argv), vim.inspect(argv))
    end)
  end)

  it("recognizes nothing without the global options or with a subcommand swapped for a forbidden one", function()
    for _, g in ipairs(GOLDENS) do
      eq(nil, gitcmd().classify(vim.deepcopy(g.argv)), "no global options: " .. vim.inspect(g.argv))
      if not g.global_last then
        for _, word in ipairs(FORBIDDEN) do
          local argv = golden(g.argv)
          argv[#G + 1] = word
          eq(nil, gitcmd().classify(argv), vim.inspect(argv))
        end
      end
    end
  end)

  it("property: never raises, and answers nil for anything that is not a list of strings", function()
    property(300, function(rand)
      local v = GARBAGE[rand(1, #GARBAGE)](rand)
      if rand(1, 2) == 1 then
        v = golden({ "merge-base", A, v })
      end
      return { v = v }
    end, function(c)
      local ok, r = pcall(gitcmd().classify, c.v)
      truthy(ok, "classify raised: " .. tostring(r))
      local strings = type(c.v) == "table"
      for _, a in ipairs(strings and c.v or {}) do
        strings = strings and type(a) == "string"
      end
      if not strings then
        eq(nil, r, vim.inspect(c.v))
      end
    end)
  end)
end)
