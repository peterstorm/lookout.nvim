-- core/panel: a Review and its PanelModel -> the panel's PanelLine[] (AD-19, FR-031, FR-032; CT-5 and
-- CT-6 fix the formats: types/review.lua, types/comments.lua, tests/acceptance/review_panel_spec.lua).
-- Pure. Goldens cover every ChecksState, every Byline variant (checkout, unknown actors, ages), the
-- optional lines (divergence, ↻, interdiff, narrowed), every section collapsed and expanded, generated
-- files, threads, pending and outdated drafts and notes, commits and expanded diffs with hunk actions.
-- Properties: every line has an action, spans stay inside their line, folds name the line's section.

local function panel()
  return require("lookout.core.panel")
end

local review_core = require("lookout.core.review")

local HEAD = ("a"):rep(40)
local BASE = ("b"):rep(40)
local OLD = ("c"):rep(40)
local C1 = ("1"):rep(40)
local C2 = ("2"):rep(40)
local MB = ("e"):rep(40)
local BLOB = { auth = ("d1"):rep(20), token = ("d2"):rep(20), user = ("d3"):rep(20), util = ("d4"):rep(20), gen = ("d5"):rep(20), lock = ("d6"):rep(20) }
local NOW = 1765411200
local DAY = 86400

local ALICE = { kind = "user", login = "alice" }
local BOB = { kind = "user", login = "bob" }
local CAROL = { kind = "user", login = "carol" }
local UNKNOWN = { kind = "unknown" }

local pr_core = require("core.support.pr").between(BASE, HEAD)

local function open_pr(pr_overrides, mode)
  return { kind = "open_pr", pr = pr_core(pr_overrides), mode = mode or { kind = "snapshot" } }
end

local TARGETS = {
  merged_pr = { kind = "merged_pr", pr = pr_core({ number = 120, title = "Add login form" }), merged_by = BOB, merged_at = NOW - 3 * DAY },
  closed_pr = { kind = "closed_pr", pr = pr_core({ number = 130, title = "Drop sessions" }), closed_by = CAROL, closed_at = NOW - 2 * DAY },
  commit = { kind = "commit", sha = HEAD, parent = BASE, subject = "Trim the old module", message = "Trim the old module", author = "Carol" },
  branch = { kind = "branch", head = { kind = "branch", name = "feature/notes", oid = HEAD }, base_branch = "main", merge_base = MB, root = "/repo" },
  since_last_look = { kind = "since_last_look", branch = "main", from = OLD, to = HEAD, groups = {} },
}

local entry = require("core.support.pr").entry

---The review world's seven files (review_panel_spec's FILES_GOLDEN).
local function files(overrides)
  overrides = overrides or {}
  local function e(path, status, blob, extra)
    return entry(path, status, blob, vim.tbl_extend("force", extra or {}, overrides[path] or {}))
  end
  return {
    e("gen/schema.lua", "M", BLOB.gen, { generated = true }),
    e("package-lock.json", "M", BLOB.lock, { generated = true }),
    e("src/auth.lua", "M", BLOB.auth, { additions = 4, deletions = 2 }),
    e("src/old.lua", "D", nil, { additions = 0, deletions = 10 }),
    e("src/token.lua", "A", BLOB.token, { additions = 12, deletions = 0 }),
    e("src/user.lua", "M", BLOB.user),
    e("src/util.lua", "M", BLOB.util),
  }
end

local function empty_doc()
  return { schema = 1, key = { kind = "pr", number = 142 }, drafts = {}, viewed = {}, notes = {}, refused = {}, submissions = {} }
end

local function viewed_doc(marks)
  local doc = empty_doc()
  for path, blob in pairs(marks) do
    doc.viewed[path] = { deleted = false, rev = "r1", value = { path = path, blob = blob } }
  end
  return doc
end

local function model(r, overrides)
  return vim.tbl_extend("force", {
    header = review_core.header(r, { now = NOW }),
    doc = empty_doc(),
    drafts = {},
    outdated = {},
    threads = {},
    notes = {},
    description = { "Moves session handling into auth.", "Adds a token module." },
    commits = { { sha = C1, subject = "Harden session cookie" }, { sha = C2, subject = "Add token module" } },
    expanded_diffs = {},
    now = NOW,
  }, overrides or {})
end

local function review(target, opts)
  opts = opts or {}
  local r = review_core.new(target or open_pr(), opts.files or files())
  if opts.ref then
    r = review_core.with_ref(r, opts.ref)
  end
  return vim.tbl_extend("force", r, opts.fields or {})
end

local function render(r, overrides)
  return panel().render(r, model(r, overrides))
end

local function texts(lines)
  return vim.tbl_map(function(l)
    return l.text
  end, lines)
end

local function find(lines, pattern)
  for i, l in ipairs(lines) do
    if l.text:find(pattern) then
      return i, l
    end
  end
  return nil
end

---The lines of section `id` (its header and entries), by their fold.
local function section(lines, id)
  return vim.tbl_filter(function(l)
    return l.fold == id
  end, lines)
end

local function R(first, last)
  return { first = first, last = last or first }
end

local function comment(author, body)
  return { id = "C", database_id = 1, author = author, body = body, created_at = NOW, url = "https://github.com/x/y/pull/1#discussion_r1" }
end

local function thread(id, path, anchor, resolved, author, body)
  return { id = id, path = path, anchor = anchor, resolved = resolved or false, comments = { comment(author or ALICE, body or "a comment") } }
end

local function line_draft(id, path, line, body, snapshot)
  return { kind = "line", id = id, path = path, side = "RIGHT", commit = OLD, line = line, snapshot = snapshot or { "code " .. line }, body = body }
end

local function range_draft(id, path, first, last, body, snapshot)
  return { kind = "range", id = id, path = path, side = "RIGHT", commit = OLD, range = R(first, last), snapshot = snapshot, body = body }
end

local function placed(d, relocation)
  return { kind = "lines", draft = d, relocation = relocation }
end

-- The whole panel ------------------------------------------------------------------------------------------

describe("panel.render: the whole panel", function()
  it("renders the review world's open PR as CT-5's golden, threads unmasked", function()
    local r = review(open_pr(), { files = files({ ["src/auth.lua"] = { threads = 2 } }) })
    local lines = render(r, {
      threads = {
        thread("T2", "src/auth.lua", { kind = "lines", side = "RIGHT", range = R(52) }, true, BOB, "use a constant here"),
        thread("T1", "src/auth.lua", { kind = "lines", side = "RIGHT", range = R(40, 41) }, false, ALICE, "should this be httpOnly?\nand Secure?"),
      },
    })
    eq({
      "#142 Refactor auth",
      "alice → main · ✓ checks · snapshot",
      "▸ Description",
      "Files  0/7 viewed",
      "    M src/auth.lua  💬2  +4 −2",
      "    D src/old.lua  −10",
      "    A src/token.lua  +12",
      "    M src/user.lua  +1 −1",
      "    M src/util.lua  +1 −1",
      "  ▸ 2 generated (gen/schema.lua …) collapsed",
      "Threads  1 open · 1 resolved",
      "  ● src/auth.lua:40  alice: should this be httpOnly?",
      "  ✓ src/auth.lua:52  bob: use a constant here",
      "Pending  0 drafts",
      "Outdated  0",
      "▸ Commits (2)",
    }, texts(lines))
  end)

  it("gives every line its action and section", function()
    local r = review(open_pr())
    local lines = render(r, { threads = { thread("T1", "src/auth.lua", { kind = "lines", side = "RIGHT", range = R(40) }) } })
    local want = {
      { { kind = "target" }, nil },
      { { kind = "target" }, nil },
      { { kind = "toggle", section = "description" }, "description" },
      { { kind = "toggle", section = "files" }, "files" },
      { { kind = "file", path = "src/auth.lua" }, "files" },
      { { kind = "file", path = "src/old.lua" }, "files" },
      { { kind = "file", path = "src/token.lua" }, "files" },
      { { kind = "file", path = "src/user.lua" }, "files" },
      { { kind = "file", path = "src/util.lua" }, "files" },
      { { kind = "generated" }, "files" },
      { { kind = "toggle", section = "threads" }, "threads" },
      { { kind = "thread", id = "T1" }, "threads" },
      { { kind = "toggle", section = "pending" }, "pending" },
      { { kind = "toggle", section = "outdated" }, "outdated" },
      { { kind = "toggle", section = "commits" }, "commits" },
    }
    eq(#want, #lines)
    for i, w in ipairs(want) do
      eq(w[1], lines[i].action, "line " .. i .. "'s action")
      eq(w[2], lines[i].fold, "line " .. i .. "'s section")
    end
  end)

  it("renders the same lines for the same review and model (pure, arguments untouched)", function()
    local r = review(open_pr())
    local m = model(r, { threads = { thread("T1", "src/a.lua", { kind = "file" }) } })
    local r0, m0 = vim.deepcopy(r), vim.deepcopy(m)
    local first = panel().render(r, m)
    eq(first, panel().render(r, m))
    eq(r0, r, "the review is unchanged")
    eq(m0, m, "the model is unchanged")
  end)
end)

-- Header (AD-19) -----------------------------------------------------------------------------------------------

describe("panel.render: line 2 per ChecksState", function()
  local CASES = {
    { checks = "passing", part = "✓ checks", hl = "LookoutChecksPass" },
    { checks = "failing", part = "✗ checks", hl = "LookoutChecksFail" },
    { checks = "pending", part = "● checks", hl = "LookoutChecksPending" },
  }
  for _, c in ipairs(CASES) do
    it(("a %s rollup reads %q, highlighted %s"):format(c.checks, c.part, c.hl), function()
      local lines = render(review(open_pr({ checks = c.checks })))
      local want = "alice → main · " .. c.part .. " · snapshot"
      eq(want, lines[2].text)
      local col = want:find(c.part, 1, true) - 1
      eq({ { col = col, end_col = col + #c.part, hl = c.hl } }, lines[2].spans)
    end)
  end

  it("no rollup reads no checks part and no highlight", function()
    local lines = render(review(open_pr({ checks = "none" })))
    eq("alice → main · snapshot", lines[2].text)
    eq({}, lines[2].spans)
  end)

  it("merged and closed PRs show their checks too", function()
    local merged = render(review(vim.tbl_extend("force", TARGETS.merged_pr, { pr = pr_core({ number = 120, title = "Add login form", checks = "failing" }) })))
    eq("alice → main · ✗ checks · merged by bob · 3d ago", merged[2].text)
    eq("LookoutChecksFail", merged[2].spans[1].hl)
  end)
end)

describe("panel.render: every Byline variant", function()
  it("open PR, snapshot", function()
    eq({ "#142 Refactor auth", "alice → main · ✓ checks · snapshot" }, vim.list_slice(texts(render(review(open_pr()))), 1, 2))
  end)

  it("open PR, checked out on the user's branch", function()
    local r = review(open_pr(nil, { kind = "checked_out", owner = "user", root = "/repo", local_only = 0, pr_only = 0 }))
    local lines = texts(render(r))
    eq("alice → main · ✓ checks · checked out", lines[2])
    eq("▸ Description", lines[3], "no divergence line at the PR's head")
  end)

  it("open PR, checked out on lookout's private worktree", function()
    local r = review(open_pr(nil, { kind = "checked_out", owner = "private", root = "/wt", local_only = 0, pr_only = 0 }))
    eq("alice → main · ✓ checks · checked out · private", render(r)[2].text)
  end)

  it("open PR by an unknown author", function()
    eq("unknown → main · ✓ checks · snapshot", render(review(open_pr({ author = UNKNOWN })))[2].text)
  end)

  it("merged PR: merged by <who> · <age>, unknown for a null merger", function()
    local lines = texts(render(review(TARGETS.merged_pr)))
    eq({ "#120 Add login form", "alice → main · ✓ checks · merged by bob · 3d ago", "▸ Description" }, vim.list_slice(lines, 1, 3))
    local unknown = vim.tbl_extend("force", TARGETS.merged_pr, { merged_by = UNKNOWN })
    eq("alice → main · ✓ checks · merged by unknown · 3d ago", render(review(unknown))[2].text)
  end)

  it("closed PR: closed without merging by <who> · <age>", function()
    local lines = texts(render(review(TARGETS.closed_pr)))
    eq({ "#130 Drop sessions", "alice → main · ✓ checks · closed without merging by carol · 2d ago" }, vim.list_slice(lines, 1, 2))
    local unknown = vim.tbl_extend("force", TARGETS.closed_pr, { closed_by = UNKNOWN })
    eq("alice → main · ✓ checks · closed without merging by unknown · 2d ago", render(review(unknown))[2].text)
  end)

  it("commit: its short SHA and subject, then the author; no checks part", function()
    local lines = render(review(TARGETS.commit))
    eq({ "aaaaaaa Trim the old module", "commit aaaaaaa · Carol" }, vim.list_slice(texts(lines), 1, 2))
    eq({}, lines[2].spans)
  end)

  it("branch: <branch> → <merge-base short>", function()
    eq({ "feature/notes", "feature/notes → eeeeeee" }, vim.list_slice(texts(render(review(TARGETS.branch))), 1, 2))
  end)

  it("catch-up: <branch> · <from>..<to>", function()
    eq({ "main since your last look", "main · ccccccc..aaaaaaa" }, vim.list_slice(texts(render(review(TARGETS.since_last_look))), 1, 2))
  end)

  it("ages read minutes, hours and days", function()
    local function age_of(seconds)
      local t = vim.tbl_extend("force", TARGETS.merged_pr, { merged_at = NOW - seconds })
      return render(review(t))[2].text:match("merged by bob · (.*)$")
    end
    eq("just now", age_of(0))
    eq("just now", age_of(-30), "a clock ahead of the merge")
    eq("just now", age_of(59))
    eq("1m ago", age_of(60))
    eq("59m ago", age_of(3599))
    eq("1h ago", age_of(3600))
    eq("23h ago", age_of(DAY - 1))
    eq("1d ago", age_of(DAY))
    eq("3d ago", age_of(3 * DAY + 5))
  end)
end)

describe("panel.render: optional header lines", function()
  local function checked_out(local_only, pr_only)
    return open_pr(nil, { kind = "checked_out", owner = "user", root = "/repo", local_only = local_only, pr_only = pr_only })
  end

  it("a diverged checkout shows ⚠ local +N / PR +M (reviewing PR head) under the byline", function()
    local lines = render(review(checked_out(2, 1)))
    eq("⚠ local +2 / PR +1 (reviewing PR head)", lines[3].text)
    eq({ kind = "target" }, lines[3].action)
    eq(nil, lines[3].fold)
    eq("⚠ local +1 / PR +0 (reviewing PR head)", render(review(checked_out(1, 0)))[3].text)
    eq("⚠ local +0 / PR +3 (reviewing PR head)", render(review(checked_out(0, 3)))[3].text)
  end)

  it("no divergence line at the PR's head or on a snapshot", function()
    eq(nil, find(render(review(checked_out(0, 0))), "^⚠"))
    eq(nil, find(render(review(open_pr())), "^⚠"))
  end)

  it("a ref behind the head shows ↻ N commits since your last look [i], acting as i", function()
    local behind = { kind = "behind", baseline = { reviewed = OLD, commits = 3, rebased = false } }
    local lines = render(review(open_pr(), { ref = behind }))
    eq("↻ 3 commits since your last look [i]", lines[3].text)
    eq({ kind = "interdiff" }, lines[3].action)
    local one = { kind = "behind", baseline = { reviewed = OLD, commits = 1, rebased = true } }
    eq("↻ 1 commit since your last look [i]", render(review(open_pr(), { ref = one }))[3].text)
  end)

  it("divergence comes before the ↻ line", function()
    local behind = { kind = "behind", baseline = { reviewed = OLD, commits = 2, rebased = false } }
    local lines = texts(render(review(checked_out(1, 1), { ref = behind })))
    eq({ "⚠ local +1 / PR +1 (reviewing PR head)", "↻ 2 commits since your last look [i]", "▸ Description" }, vim.list_slice(lines, 3, 5))
  end)

  it("no ↻ line without a ref, at the head, or for any other target kind", function()
    eq(nil, find(render(review(open_pr())), "^↻"))
    eq(nil, find(render(review(open_pr(), { ref = { kind = "at_head" } })), "^↻"))
    for kind, t in pairs(TARGETS) do
      eq(nil, find(render(review(t)), "^↻"), kind)
    end
  end)

  it("the interdiff view names its range, keeping the ↻ line; a rebase says it includes base-branch changes", function()
    local baseline = { reviewed = OLD, commits = 3, rebased = false }
    local r = review(open_pr(), { ref = { kind = "behind", baseline = baseline } })
    r = review_core.with_view(r, { kind = "interdiff", baseline = baseline }, r.files)
    local lines = render(r)
    eq({ "↻ 3 commits since your last look [i]", "Interdiff  ccccccc..aaaaaaa" }, vim.list_slice(texts(lines), 3, 4))
    eq({ kind = "interdiff" }, lines[4].action)

    local rebased = vim.tbl_extend("force", baseline, { rebased = true })
    local rr = review(open_pr(), { ref = { kind = "behind", baseline = rebased } })
    rr = review_core.with_view(rr, { kind = "interdiff", baseline = rebased }, rr.files)
    eq(
      "Interdiff  ccccccc..aaaaaaa · rebased since your last look: includes base-branch changes",
      render(rr)[4].text
    )
  end)

  it("a narrowed view names the commit it shows, from the commit list", function()
    local r = review(open_pr(), { fields = { view = { kind = "narrowed", sha = C1 } } })
    local lines = render(r)
    eq("Narrowed to 1111111 Harden session cookie", lines[3].text)
    eq({ kind = "commit", sha = C1 }, lines[3].action)
    local unknown = review(open_pr(), { fields = { view = { kind = "narrowed", sha = OLD } } })
    eq("Narrowed to ccccccc", render(unknown)[3].text, "a commit outside the list")
  end)
end)

-- Sections ------------------------------------------------------------------------------------------------------

describe("panel.render: description", function()
  it("is collapsed by default", function()
    local lines = section(render(review(open_pr())), "description")
    eq({ "▸ Description" }, texts(lines))
  end)

  it("expanded, lists its lines indented, each acting on the description", function()
    local r = review(open_pr(), { fields = { folds = { description = false } } })
    local lines = section(render(r), "description")
    eq({ "Description", "  Moves session handling into auth.", "  Adds a token module." }, texts(lines))
    eq({ kind = "toggle", section = "description" }, lines[1].action)
    eq({ kind = "description" }, lines[2].action)
    eq({ kind = "description" }, lines[3].action)
  end)

  it("expanded without a body says so", function()
    local r = review(open_pr(), { fields = { folds = { description = false } } })
    eq({ "Description", "  No description." }, texts(section(render(r, { description = {} }), "description")))
  end)
end)

describe("panel.render: files", function()
  it("marks viewed ✓, changed since viewed •, unviewed blank, and counts viewed files of all, generated included", function()
    local doc = viewed_doc({ ["src/auth.lua"] = BLOB.auth, ["src/user.lua"] = OLD, ["gen/schema.lua"] = BLOB.gen })
    local lines = texts(section(render(review(open_pr()), { doc = doc }), "files"))
    eq({
      "Files  2/7 viewed",
      "  ✓ M src/auth.lua  +4 −2",
      "    D src/old.lua  −10",
      "    A src/token.lua  +12",
      "  • M src/user.lua  +1 −1",
      "    M src/util.lua  +1 −1",
      "  ▸ 2 generated (gen/schema.lua …) collapsed",
    }, lines)
  end)

  it("names a renamed file's origin, and drops zero counts and threads", function()
    local r = review(open_pr(), {
      files = {
        entry("src/new.lua", "R", BLOB.user, { old_path = "src/was.lua", additions = 0, deletions = 0 }),
        entry("src/copy.lua", "C", BLOB.util, { old_path = "src/orig.lua", additions = 2, deletions = 0, threads = 1 }),
      },
    })
    eq({
      "Files  0/2 viewed",
      "    C src/copy.lua ← src/orig.lua  💬1  +2",
      "    R src/new.lua ← src/was.lua",
    }, texts(section(render(r), "files")))
  end)

  it("one generated file has no ellipsis", function()
    local r = review(open_pr(), { files = { entry("a.lua", "M", BLOB.user), entry("yarn.lock", "M", BLOB.lock, { generated = true }) } })
    eq("  ▸ 1 generated (yarn.lock) collapsed", section(render(r), "files")[3].text)
  end)

  it("expanded generated files follow their line, which keeps its action", function()
    local r = review(open_pr(), { fields = { generated_expanded = true } })
    local lines = section(render(r), "files")
    eq({
      "  ▾ 2 generated",
      "    M gen/schema.lua  +1 −1",
      "    M package-lock.json  +1 −1",
    }, vim.list_slice(texts(lines), 7, 9))
    eq({ kind = "generated" }, lines[7].action)
    eq({ kind = "file", path = "package-lock.json" }, lines[9].action)
  end)

  it("no generated line without generated files", function()
    local r = review(open_pr(), { files = { entry("a.lua", "M", BLOB.user) } })
    eq({ "Files  0/1 viewed", "    M a.lua  +1 −1" }, texts(section(render(r), "files")))
  end)

  it("collapsed, the section is its header alone", function()
    local r = review(open_pr(), { fields = { folds = { files = true } } })
    local lines = section(render(r), "files")
    eq({ "▸ Files  0/7 viewed" }, texts(lines))
    eq({ kind = "toggle", section = "files" }, lines[1].action)
  end)

  it("an expanded file shows its diff under its line, each line acting on its head line", function()
    local r = review(open_pr(), { fields = { expanded = { ["src/user.lua"] = true } } })
    local diff = {
      path = "src/user.lua",
      status = "M",
      binary = false,
      hunks = {
        { old_start = 9, old_count = 3, new_start = 9, new_count = 3, old_lines = { "a", "old", "c" }, new_lines = { "a", "new", "c" } },
        { old_start = 20, old_count = 1, new_start = 19, new_count = 0, old_lines = { "gone" }, new_lines = {} },
        { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "top" } },
      },
    }
    local lines = render(r, { expanded_diffs = { ["src/user.lua"] = diff, ["src/util.lua"] = diff } })
    local at = find(lines, "src/user.lua")
    local got = vim.list_slice(lines, at + 1, at + 9)
    eq({
      "      @@ -9,3 +9,3 @@",
      "       a",
      "      -old",
      "      +new",
      "       c",
      "      @@ -20,1 +19,0 @@",
      "      -gone",
      "      @@ -0,0 +1,1 @@",
      "      +top",
    }, texts(got))
    eq({ 9, 9, 10, 10, 11, 19, 19, 1, 1 }, vim.tbl_map(function(l)
      eq("hunk", l.action.kind)
      eq("src/user.lua", l.action.path)
      eq("files", l.fold)
      return l.action.line
    end, got))
    eq({ { col = 6, end_col = #"      -old", hl = "DiffDelete" } }, got[3].spans)
    eq({ { col = 6, end_col = #"      +new", hl = "DiffAdd" } }, got[4].spans)
    eq({}, got[2].spans)
    eq("    M src/util.lua  +1 −1", lines[at + 10].text, "a file not expanded shows no diff")
  end)

  it("a mid-hunk deletion acts on the head line it was above; one after the last head line, the line it followed", function()
    local r = review(open_pr(), { fields = { expanded = { ["src/user.lua"] = true } } })
    local diff = {
      path = "src/user.lua",
      status = "M",
      binary = false,
      hunks = {
        { old_start = 9, old_count = 3, new_start = 9, new_count = 2, old_lines = { "a", "gone", "b" }, new_lines = { "a", "b" } },
        { old_start = 30, old_count = 3, new_start = 29, new_count = 2, old_lines = { "c", "d", "tail" }, new_lines = { "c", "d" } },
      },
    }
    local lines = render(r, { expanded_diffs = { ["src/user.lua"] = diff } })
    local at = find(lines, "src/user.lua")
    local got = vim.list_slice(lines, at + 1, at + 8)
    eq({
      "      @@ -9,3 +9,2 @@",
      "       a",
      "      -gone",
      "       b",
      "      @@ -30,3 +29,2 @@",
      "       c",
      "       d",
      "      -tail",
    }, texts(got))
    eq({ 9, 9, 10, 10, 29, 29, 30, 30 }, vim.tbl_map(function(l)
      eq({ kind = "hunk", path = "src/user.lua", line = l.action.line }, l.action)
      return l.action.line
    end, got))
    eq({ { col = 6, end_col = #"      -gone", hl = "DiffDelete" } }, got[3].spans)
    eq({ { col = 6, end_col = #"      -tail", hl = "DiffDelete" } }, got[8].spans)
  end)

  it("an expanded binary file says so; an expanded file whose diff is not loaded yet shows nothing more", function()
    local r = review(open_pr(), { fields = { expanded = { ["src/user.lua"] = true, ["src/util.lua"] = true } } })
    local lines = render(r, { expanded_diffs = { ["src/user.lua"] = { path = "src/user.lua", status = "M", binary = true, hunks = {} } } })
    local at = find(lines, "src/user.lua")
    eq("      binary file", lines[at + 1].text)
    eq({ kind = "file", path = "src/user.lua" }, lines[at + 1].action)
    eq("    M src/util.lua  +1 −1", lines[at + 2].text)
    eq("  ▸ 2 generated (gen/schema.lua …) collapsed", lines[at + 3].text)
  end)
end)

describe("panel.render: a catch-up's files, grouped by what landed them (CT-9)", function()
  local DAVE = { kind = "user", login = "dave" }

  local function pr_group(number, title, author, commit, group_files)
    local pr = { number = number, title = title, author = author, base_ref = "main", state = { kind = "merged", at = NOW } }
    return { kind = "pr", pr = pr, commit = commit, files = group_files }
  end

  local function direct(commit, subject, group_files)
    return { kind = "direct", commit = commit, subject = subject, files = group_files }
  end

  ---#120 and #121 both changed src/user.lua; #121 also a generated file; a direct push src/old.lua.
  local function catch_up(groups, opts)
    opts = opts or {}
    local target = vim.tbl_extend("force", TARGETS.since_last_look, {
      groups = groups or {
        pr_group(120, "Add login form", CAROL, C1, { entry("src/user.lua", "M", BLOB.auth, { additions = 2, deletions = 2 }) }),
        pr_group(121, "Speed up util", DAVE, C2, {
          entry("gen/schema.lua", "M", BLOB.gen),
          entry("src/user.lua", "M", BLOB.user, { additions = 1, deletions = 0 }),
          entry("src/util.lua", "M", BLOB.util),
        }),
        direct(HEAD, "Trim the old module", { entry("src/old.lua", "M", BLOB.lock) }),
      },
    })
    return review(target, {
      files = opts.files or {
        entry("gen/schema.lua", "M", BLOB.gen, { generated = true }),
        entry("src/old.lua", "M", BLOB.lock),
        entry("src/user.lua", "M", BLOB.user, { additions = 3, deletions = 2, threads = 1 }),
        entry("src/util.lua", "M", BLOB.util),
      },
      fields = opts.fields,
    })
  end

  it("lists each group's line, #<n> <title> · <author> or a direct push's <short> <subject>, then that group's files", function()
    local doc = viewed_doc({ ["src/user.lua"] = BLOB.user })
    local lines = section(render(catch_up(), { doc = doc }), "files")
    eq({
      "Files  1/4 viewed",
      "  #120 Add login form · carol",
      "  ✓ M src/user.lua  💬1  +2 −2",
      "  #121 Speed up util · dave",
      "  ✓ M src/user.lua  💬1  +1",
      "    M src/util.lua  +1 −1",
      "  aaaaaaa Trim the old module · direct push",
      "    M src/old.lua  +1 −1",
      "  ▸ 1 generated (gen/schema.lua) collapsed",
    }, texts(lines))
  end)

  it("a group line acts on the commit that landed it, a file line on its file, all in the Files section", function()
    local lines = section(render(catch_up()), "files")
    eq({
      { kind = "toggle", section = "files" },
      { kind = "commit", sha = C1 },
      { kind = "file", path = "src/user.lua" },
      { kind = "commit", sha = C2 },
      { kind = "file", path = "src/user.lua" },
      { kind = "file", path = "src/util.lua" },
      { kind = "commit", sha = HEAD },
      { kind = "file", path = "src/old.lua" },
      { kind = "generated" },
    }, vim.tbl_map(function(l)
      return l.action
    end, lines))
    for _, l in ipairs(lines) do
      eq("files", l.fold)
    end
  end)

  it("a group's file shows the review's mark and threads but the group's own change and counts", function()
    local r = catch_up({
      pr_group(121, "Speed up util", DAVE, C2, { entry("src/new.lua", "R", BLOB.util, { old_path = "src/was.lua", additions = 0, deletions = 0 }) }),
    }, { files = { entry("src/new.lua", "A", BLOB.util, { additions = 9, deletions = 0, threads = 2 }) } })
    local doc = viewed_doc({ ["src/new.lua"] = OLD })
    eq({ "Files  0/1 viewed", "  #121 Speed up util · dave", "  • R src/new.lua ← src/was.lua  💬2" }, texts(section(render(r, { doc = doc }), "files")))
  end)

  it("a file the review does not list (changed, then changed back) still shows under its group, unviewed", function()
    local r = catch_up({ direct(C1, "Try a thing", { entry("src/tmp.lua", "A", BLOB.user, { deletions = 0 }) }) }, { files = {} })
    eq({ "Files  0/0 viewed", "  1111111 Try a thing · direct push", "    A src/tmp.lua  +1" }, texts(section(render(r), "files")))
  end)

  it("an unknown PR author reads unknown; a group whose files are all generated keeps its line", function()
    local r = catch_up({
      pr_group(122, "Regenerate schema", UNKNOWN, C1, { entry("gen/schema.lua", "M", BLOB.gen) }),
    }, { files = { entry("gen/schema.lua", "M", BLOB.gen, { generated = true }) } })
    eq({
      "Files  0/1 viewed",
      "  #122 Regenerate schema · unknown",
      "  ▸ 1 generated (gen/schema.lua) collapsed",
    }, texts(section(render(r), "files")))
  end)

  it("expanded generated files follow the generated line, after every group", function()
    local lines = texts(section(render(catch_up(nil, { fields = { generated_expanded = true } })), "files"))
    eq({ "  ▾ 1 generated", "    M gen/schema.lua  +1 −1" }, vim.list_slice(lines, 9, 10))
    eq(10, #lines)
  end)

  it("an expanded file shows its diff under each of its lines, in every group that changed it", function()
    local r = catch_up(nil, { fields = { expanded = { ["src/user.lua"] = true } } })
    local diff = {
      path = "src/user.lua",
      status = "M",
      binary = false,
      hunks = { { old_start = 3, old_count = 1, new_start = 3, new_count = 1, old_lines = { "u3 = 3" }, new_lines = { "u3 = 33" } } },
    }
    local lines = section(render(r, { expanded_diffs = { ["src/user.lua"] = diff } }), "files")
    eq({
      "  #120 Add login form · carol",
      "    M src/user.lua  💬1  +2 −2",
      "      @@ -3,1 +3,1 @@",
      "      -u3 = 3",
      "      +u3 = 33",
      "  #121 Speed up util · dave",
      "    M src/user.lua  💬1  +1",
      "      @@ -3,1 +3,1 @@",
      "      -u3 = 3",
      "      +u3 = 33",
      "    M src/util.lua  +1 −1",
    }, texts(vim.list_slice(lines, 2, 12)))
    eq({ kind = "hunk", path = "src/user.lua", line = 3 }, lines[6].action)
    eq({ kind = "hunk", path = "src/user.lua", line = 3 }, lines[11].action)
  end)

  it("without groups the section is its header (and generated line) alone; collapsed, its header alone", function()
    eq({ "Files  0/0 viewed" }, texts(section(render(catch_up({}, { files = {} })), "files")))
    local collapsed = catch_up(nil, { fields = { folds = { files = true } } })
    eq({ "▸ Files  0/4 viewed" }, texts(section(render(collapsed), "files")))
  end)

  it("every group line holds its PR or commit, and the files after it until the next group line are that group's", function()
    property(function(rand)
      local groups, paths = {}, { "a.lua", "b/c.lua", "d.lua", "e/f.lua" }
      for g = 1, rand(0, 4) do
        local gfiles = {}
        for _, p in ipairs(paths) do
          if rand(1, 2) == 1 then
            gfiles[#gfiles + 1] = entry(p, "M", BLOB.user)
          end
        end
        groups[g] = rand(1, 2) == 1 and pr_group(100 + g, "PR " .. g, BOB, C1, gfiles) or direct(C2, "push " .. g, gfiles)
      end
      return groups
    end, function(groups)
      local lines = section(render(catch_up(groups, { files = {} })), "files")
      local got, g = {}, 0
      for i = 2, #lines do
        if lines[i].action.kind == "commit" then
          g = g + 1
          got[g] = {}
          local want = groups[g].kind == "pr" and ("#%d %s"):format(groups[g].pr.number, groups[g].pr.title) or groups[g].subject
          truthy(lines[i].text:find(want, 1, true), ("group %d's line %q holds %q"):format(g, lines[i].text, want))
        else
          got[g][#got[g] + 1] = lines[i].action.path
        end
      end
      eq(#groups, g)
      for k, group in ipairs(groups) do
        eq(vim.tbl_map(function(f)
          return f.path
        end, group.files), got[k], "group " .. k .. "'s files")
      end
    end)
  end)
end)

describe("panel.render: threads", function()
  it("lists every thread in path and line order: lines, file-level and outdated, unknown authors", function()
    local lines = section(render(review(open_pr()), {
      threads = {
        thread("T3", "src/b.lua", { kind = "outdated", original = R(7, 9) }, false, UNKNOWN, "stale?"),
        thread("T2", "src/a.lua", { kind = "lines", side = "LEFT", range = R(12) }, true, BOB, "left side\r\nmore"),
        thread("T4", "src/b.lua", { kind = "lines", side = "RIGHT", range = R(3) }, false, CAROL, ""),
        thread("T1", "src/a.lua", { kind = "file" }, false, ALICE, "whole file"),
        thread("T5", "src/a.lua", { kind = "lines", side = "RIGHT", range = R(12) }, false, ALICE, "same line, later"),
      },
    }), "threads")
    eq({
      "Threads  4 open · 1 resolved",
      "  ● src/a.lua  alice: whole file",
      "  ✓ src/a.lua:12  bob: left side",
      "  ● src/a.lua:12  alice: same line, later",
      "  ● src/b.lua:3  carol:",
      "  ● src/b.lua:7 (outdated)  unknown: stale?",
    }, texts(lines))
    eq({ "T1", "T2", "T5", "T4", "T3" }, vim.tbl_map(function(l)
      return l.action.id
    end, vim.list_slice(lines, 2)))
  end)

  it("collapsed, the section is its header alone", function()
    local r = review(open_pr(), { fields = { folds = { threads = true } } })
    local lines = section(render(r, { threads = { thread("T1", "a.lua", { kind = "file" }) } }), "threads")
    eq({ "▸ Threads  1 open · 0 resolved" }, texts(lines))
  end)
end)

describe("panel.render: pending and outdated drafts", function()
  local d40 = line_draft("D40", "src/auth.lua", 40, "nit: rename\nsecond line")
  local d32 = line_draft("D32", "src/auth.lua", 32, "check secure", { "local secure = true" })
  local d10 = range_draft("D10", "src/a.lua", 10, 12, "range", { "x", "y", "z" })
  local df = { kind = "file", id = "DF", path = "src/b.lua", side = "RIGHT", commit = OLD, body = "file-level" }

  it("lists placed drafts at their lines, ↷ when they moved, a file draft at its path", function()
    local lines = section(render(review(open_pr()), {
      drafts = {
        placed(d40, { kind = "drifted", range = R(42) }),
        { kind = "file", draft = df },
        placed(d10, { kind = "anchored", range = R(10, 12) }),
      },
    }), "pending")
    eq({
      "Pending  3 drafts",
      "  src/a.lua:10-12  range",
      "  src/auth.lua:42 ↷  nit: rename",
      "  src/b.lua  file-level",
    }, texts(lines))
    eq({ kind = "draft", id = "D10" }, lines[2].action)
    eq({ kind = "draft", id = "DF" }, lines[4].action)
  end)

  it("counts one draft in the singular", function()
    local lines = section(render(review(open_pr()), { drafts = { placed(d40, { kind = "anchored", range = R(40) }) } }), "pending")
    eq({ "Pending  1 draft", "  src/auth.lua:40  nit: rename" }, texts(lines))
  end)

  it("lists outdated drafts at their original lines, quoting their code, wherever the model holds them", function()
    local lines = render(review(open_pr()), {
      drafts = { placed(d40, { kind = "anchored", range = R(40) }), placed(d10, { kind = "outdated" }) },
      outdated = { placed(d32, { kind = "outdated" }) },
    })
    eq({ "Pending  1 draft", "  src/auth.lua:40  nit: rename" }, texts(section(lines, "pending")))
    local outdated = section(lines, "outdated")
    eq({
      "Outdated  2",
      "  src/a.lua:10-12  range",
      "    > x",
      "    > y",
      "    > z",
      "  src/auth.lua:32  check secure",
      "    > local secure = true",
    }, texts(outdated))
    for i = 2, 5 do
      eq({ kind = "draft", id = "D10" }, outdated[i].action)
    end
    eq({ kind = "draft", id = "D32" }, outdated[7].action)
  end)

  it("a draft in both lists is listed once", function()
    local p = placed(d32, { kind = "outdated" })
    local lines = section(render(review(open_pr()), { drafts = { p }, outdated = { p } }), "outdated")
    eq({ "Outdated  1", "  src/auth.lua:32  check secure", "    > local secure = true" }, texts(lines))
  end)

  it("collapsed, each section is its header alone", function()
    local r = review(open_pr(), { fields = { folds = { pending = true, outdated = true } } })
    local lines = render(r, { drafts = { placed(d40, { kind = "anchored", range = R(40) }) }, outdated = { placed(d32, { kind = "outdated" }) } })
    eq({ "▸ Pending  1 draft" }, texts(section(lines, "pending")))
    eq({ "▸ Outdated  1" }, texts(section(lines, "outdated")))
  end)
end)

describe("panel.render: local notes", function()
  local function note(id, path, first, last, body, snapshot)
    return { kind = "lines", id = id, path = path, rev = { kind = "worktree" }, range = R(first, last), snapshot = snapshot, body = body }
  end

  it("a target without a PR lists its notes as pending (↷ when moved) and outdated (code quoted)", function()
    local lines = render(review(TARGETS.branch), {
      notes = {
        { kind = "lines", note = note("N8", "src/util.lua", 8, 8, "note on t8", { "local t8 = 8" }), relocation = { kind = "drifted", range = R(10) } },
        { kind = "lines", note = note("N3", "src/util.lua", 3, 3, "note on t3", { "local t3 = 3" }), relocation = { kind = "outdated" } },
        { kind = "file", note = { kind = "file", id = "NF", path = "src/a.lua", rev = { kind = "worktree" }, body = "about a" } },
      },
    })
    eq({ "Pending  2 notes", "  src/a.lua  about a", "  src/util.lua:10 ↷  note on t8" }, texts(section(lines, "pending")))
    eq({ "Outdated  1", "  src/util.lua:3  note on t3", "    > local t3 = 3" }, texts(section(lines, "outdated")))
    eq({ kind = "draft", id = "N8" }, section(lines, "pending")[3].action)
  end)

  it("one note in the singular, none in the plural", function()
    local one = render(review(TARGETS.commit), {
      notes = { { kind = "file", note = { kind = "file", id = "NF", path = "a.lua", rev = { kind = "commit", sha = HEAD }, body = "x" } } },
    })
    eq("Pending  1 note", section(one, "pending")[1].text)
    eq("Pending  0 notes", section(render(review(TARGETS.since_last_look)), "pending")[1].text)
  end)
end)

describe("panel.render: commits", function()
  it("collapsed by default, counting the commits", function()
    eq({ "▸ Commits (2)" }, texts(section(render(review(open_pr())), "commits")))
  end)

  it("expanded, lists every commit oldest first, each acting on its SHA", function()
    local r = review(open_pr(), { fields = { folds = { commits = false } } })
    local lines = section(render(r), "commits")
    eq({ "Commits (2)", "  1111111 Harden session cookie", "  2222222 Add token module" }, texts(lines))
    eq({ kind = "commit", sha = C1 }, lines[2].action)
    eq({ kind = "commit", sha = C2 }, lines[3].action)
  end)
end)

-- Properties ----------------------------------------------------------------------------------------------------

describe("panel.render: properties", function()
  local KINDS = { "open_pr", "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }
  local SECTIONS = { "description", "files", "threads", "pending", "outdated", "commits" }
  local ACTION_KINDS = { file = true, hunk = true, thread = true, draft = true, commit = true, toggle = true, interdiff = true, description = true, generated = true, target = true }
  local STATUSES = { "A", "M", "D", "R", "C" }
  local CHECKS = { "passing", "failing", "pending", "none" }

  local function gen(rand)
    local kind = KINDS[rand(1, #KINDS)]
    local target
    if kind == "open_pr" then
      local mode = rand(1, 2) == 1 and { kind = "snapshot" }
        or { kind = "checked_out", owner = rand(1, 2) == 1 and "user" or "private", root = "/r", local_only = rand(0, 3), pr_only = rand(0, 3) }
      target = open_pr({ checks = CHECKS[rand(1, 4)], author = rand(1, 3) == 1 and UNKNOWN or ALICE }, mode)
    else
      target = TARGETS[kind]
    end
    local fs = {}
    if kind == "since_last_look" then
      -- one direct push that changed every file, in path order: the listing below holds unchanged
      target = vim.tbl_extend("force", target, { groups = { { kind = "direct", commit = C1, subject = "push", files = fs } } })
    end
    for i = 1, rand(0, 6) do
      local status = STATUSES[rand(1, #STATUSES)]
      local path = ("f%d/file%d.lua"):format(i, rand(1, 99))
      fs[#fs + 1] = entry(path, status, status ~= "D" and BLOB.user or nil, {
        old_path = (status == "R" or status == "C") and "was.lua" or nil,
        additions = rand(0, 5),
        deletions = rand(0, 5),
        generated = rand(1, 3) == 1,
        threads = rand(0, 2),
      })
    end
    local folds, expanded, diffs = {}, {}, {}
    for _, s in ipairs(SECTIONS) do
      if rand(1, 3) == 1 then
        folds[s] = rand(1, 2) == 1
      end
    end
    for _, f in ipairs(fs) do
      if rand(1, 2) == 1 then
        expanded[f.path] = true
        local old_lines, new_lines = {}, {}
        for k = 1, rand(0, 3) do
          old_lines[k] = "o" .. k
        end
        for k = 1, rand(0, 3) do
          new_lines[k] = "n" .. k
        end
        diffs[f.path] = {
          path = f.path,
          status = "M",
          binary = rand(1, 5) == 1,
          hunks = { { old_start = rand(0, 9), old_count = #old_lines, new_start = rand(0, 9), new_count = #new_lines, old_lines = old_lines, new_lines = new_lines } },
        }
      end
    end
    local r = review_core.new(target, fs)
    if kind == "open_pr" and rand(1, 2) == 1 then
      r = review_core.with_ref(r, { kind = "behind", baseline = { reviewed = OLD, commits = rand(1, 5), rebased = rand(1, 2) == 1 } })
      if rand(1, 2) == 1 then
        r = review_core.decide(r, empty_doc(), "interdiff", { line = 1, now = NOW }).review
      end
    end
    r = vim.tbl_extend("force", r, { folds = folds, expanded = expanded, generated_expanded = rand(1, 2) == 1 })
    local threads_ = {}
    for i = 1, rand(0, 4) do
      local anchors = { { kind = "file" }, { kind = "outdated", original = R(rand(1, 9)) }, { kind = "lines", side = "RIGHT", range = R(rand(1, 9)) } }
      threads_[i] = thread("T" .. i, "p" .. rand(1, 3) .. ".lua", anchors[rand(1, 3)], rand(1, 2) == 1, rand(1, 2) == 1 and UNKNOWN or BOB, "b\nc")
    end
    local drafts = {}
    for i = 1, rand(0, 4) do
      local relocs = { { kind = "outdated" }, { kind = "anchored", range = R(i) }, { kind = "drifted", range = R(i + 1) } }
      drafts[i] = placed(line_draft("D" .. i, "p.lua", i, "body " .. i), relocs[rand(1, 3)])
    end
    return { r = r, model = model(r, { threads = threads_, drafts = drafts, expanded_diffs = diffs }) }
  end

  it("every line has an action of a PanelAction kind", function()
    property(gen, function(c)
      for i, l in ipairs(panel().render(c.r, c.model)) do
        truthy(type(l.text) == "string", "line " .. i .. " has text")
        truthy(l.action and ACTION_KINDS[l.action.kind], ("line %d %q has an action"):format(i, l.text))
      end
    end)
  end)

  it("spans stay inside their line and folds name a section", function()
    local sections = {}
    for _, s in ipairs(SECTIONS) do
      sections[s] = true
    end
    property(gen, function(c)
      for _, l in ipairs(panel().render(c.r, c.model)) do
        truthy(l.fold == nil or sections[l.fold], "a section: " .. tostring(l.fold))
        for _, s in ipairs(l.spans) do
          truthy(0 <= s.col and s.col < s.end_col and s.end_col <= #l.text, ("span %d-%d in %q"):format(s.col, s.end_col, l.text))
        end
      end
    end)
  end)

  it("the header comes first, then every section in order; a collapsed section is its header alone, prefixed ▸", function()
    property(gen, function(c)
      local lines = panel().render(c.r, c.model)
      eq({ kind = "target" }, lines[1].action)
      eq({ kind = "target" }, lines[2].action)
      local order, at = {}, {}
      for i, l in ipairs(lines) do
        if l.fold and at[l.fold] == nil then
          at[l.fold] = i
          order[#order + 1] = l.fold
          eq({ kind = "toggle", section = l.fold }, l.action, "a section starts at its header")
        elseif l.fold then
          eq(order[#order], l.fold, "a section's lines are contiguous")
        else
          eq(nil, at.description, "header lines come before every section")
        end
      end
      eq(SECTIONS, order)
      for _, s in ipairs(SECTIONS) do
        local header = lines[at[s]].text
        local collapsed = review_core.collapsed(c.r, s)
        eq(collapsed, vim.startswith(header, "▸ "), s .. "'s header prefix")
        if collapsed then
          eq(1, #section(lines, s), s .. " collapsed is its header alone")
        end
      end
    end)
  end)

  it("every file of the view has one file line while its line can show, generated ones only while expanded", function()
    property(gen, function(c)
      local lines = panel().render(c.r, c.model)
      local listed = {}
      for _, l in ipairs(lines) do
        if l.action.kind == "file" and l.text:match("^  . [AMDRC] ") then
          listed[#listed + 1] = l.action.path
        end
      end
      local want = {}
      if not review_core.collapsed(c.r, "files") then
        for _, f in ipairs(c.r.files) do
          if not f.generated then
            want[#want + 1] = f.path
          end
        end
        for _, f in ipairs(c.r.files) do
          if f.generated and c.r.generated_expanded then
            want[#want + 1] = f.path
          end
        end
      end
      eq(want, listed)
    end)
  end)
end)

describe("panel.description and file_row", function()
  local panel = require("lookout.core.panel")

  it("description is a PR's body or a commit's message, a line each and safe to draw; none without either", function()
    eq({ "one", "", "two" }, panel.description({ kind = "open_pr", pr = { body = "one\r\n\r\ntwo" } }))
    eq({ "subject" }, panel.description({ kind = "commit", message = "subject" }))
    eq({}, panel.description({ kind = "merged_pr", pr = { body = "" } }))
    eq({}, panel.description({ kind = "branch" }))
    truthy(not panel.description({ kind = "commit", message = "a\27[31mb" })[1]:find("\27", 1, true))
  end)

  it("file_row is the row of the file's own line, not of a line about it; nil when none is listed", function()
    local lines = {
      { action = { kind = "target" } },
      { action = { kind = "hunk", path = "a.lua", line = 1 } },
      { action = { kind = "file", path = "a.lua" } },
    }
    eq(3, panel.file_row(lines, "a.lua"))
    eq(nil, panel.file_row(lines, "b.lua"))
  end)
end)
