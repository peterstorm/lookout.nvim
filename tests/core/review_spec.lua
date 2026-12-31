-- core/review: one tab's review state and what each review key does to it (AD-19, AD-20, AD-24, AD-25,
-- AD-27). Pure. Types: lua/lookout/types/review.lua (CT-5).
--   new            the only constructor: the reviewed head is tracked iff the target is an open PR
--   with_ref       a newly loaded head's reviewed ref: recorded resets; an interdiff view follows the ref
--   recorded       the tab recorded at its head (the record_reviewed effect's and note_review_work's step)
--   with_view      a view with the files read for it, the only way into another view; at_head: a narrowed
--                  view's files at the reviewed head's blobs
--   should_record  tracked, not recorded, ref not at the head; cas_old the CAS's old value
--   status_of      viewed | changed | unviewed from the ReviewDoc's mark and the entry's blob
--   next_unviewed, adjacent_file   navigation in panel order
--   summary        "#142 · 3/7 · 1 draft"
--   header         PanelHeader with one Byline variant per target kind
--   decide         total over (view, ref, target kind) x action -> { review, effects }; a view key leaves
--                  the view alone and its effect carries the one asked for
--   apply_diff, worktree_candidates, worktree_file, worktree_merge
--                  a working tree's files as I have them now (AS-069, FR-008): which paths, each file's
--                  content and diff, and the span's files with them

local function core()
  return require("lookout.core.review")
end

local review_doc = require("lookout.core.review_doc")
local review_keys = require("lookout.core.review_keys")
local gen = require("support.gen")

local HEAD = ("a"):rep(40)
local BASE = ("b"):rep(40)
local OLD = ("c"):rep(40)
local C1 = ("1"):rep(40)
local C2 = ("2"):rep(40)
local MB = ("e"):rep(40)
local ZERO = ("0"):rep(40)
local BLOB = { auth = ("d1"):rep(20), token = ("d2"):rep(20), user = ("d3"):rep(20), util = ("d4"):rep(20), gen = ("d5"):rep(20), lock = ("d6"):rep(20) }

local ALICE = { kind = "user", login = "alice" }
local BOB = { kind = "user", login = "bob" }

local pr_core = require("core.support.pr").between(BASE, HEAD)

---One target per ReviewTargetKind.
local TARGETS = {
  open_pr = { kind = "open_pr", pr = pr_core(), mode = { kind = "snapshot" } },
  merged_pr = { kind = "merged_pr", pr = pr_core({ number = 120, title = "Add login form" }), merged_by = BOB, merged_at = 1699000000 },
  closed_pr = { kind = "closed_pr", pr = pr_core({ number = 130, title = "Drop sessions" }), closed_by = { kind = "unknown" }, closed_at = 1699500000 },
  commit = { kind = "commit", sha = HEAD, parent = BASE, subject = "Trim the old module", message = "Trim the old module\n\nbody", author = "Carol" },
  branch = { kind = "branch", head = { kind = "branch", name = "feature/x", oid = HEAD }, base_branch = "main", merge_base = MB, root = "/repo" },
  since_last_look = { kind = "since_last_look", branch = "main", from = OLD, to = HEAD, groups = {} },
}
local KINDS = { "open_pr", "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }

local entry = require("core.support.pr").entry

---The review world's seven files, in path order.
local function files()
  return {
    entry("gen/schema.lua", "M", BLOB.gen, { generated = true }),
    entry("package-lock.json", "M", BLOB.lock, { generated = true }),
    entry("src/auth.lua", "M", BLOB.auth),
    entry("src/old.lua", "D", nil),
    entry("src/token.lua", "A", BLOB.token),
    entry("src/user.lua", "M", BLOB.user),
    entry("src/util.lua", "M", BLOB.util),
  }
end

local KEY = { kind = "pr", n = 142 }
local rev_n = 0

---`doc` with `changes` applied.
local function with_changes(doc, changes)
  local ids = {}
  for i = 1, #changes do
    rev_n = rev_n + 1
    ids[i] = "r" .. rev_n
  end
  return review_doc.apply(doc, changes, { now = 1, rev_ids = ids })
end

---A document with viewed marks: path -> blob.
local function doc_with(viewed, drafts)
  local changes = {}
  for path, blob in pairs(viewed or {}) do
    changes[#changes + 1] = { kind = "put_viewed", viewed = { path = path, blob = blob } }
  end
  for _, id in ipairs(drafts or {}) do
    changes[#changes + 1] = { kind = "put_draft", draft = { id = id, kind = "file", path = "src/auth.lua", commit = HEAD, body = "b" } }
  end
  return with_changes(review_doc.empty(KEY), changes)
end

---Every file of the review world viewed at its blob (ZERO for the deleted one), path -> blob.
local function every_viewed()
  local all = {}
  for _, f in ipairs(files()) do
    all[f.path] = f.blob or ZERO
  end
  return all
end

---A document in which every file is viewed.
local function all_viewed()
  return doc_with(every_viewed())
end

local EMPTY = review_doc.empty(KEY)
local BASELINE = { reviewed = OLD, commits = 3, rebased = false }
local BEHIND = { kind = "behind", baseline = BASELINE }

local function open_review(ref)
  local r = core().new(TARGETS.open_pr, files())
  return ref and core().with_ref(r, ref) or r
end

local function ctx(fields)
  return vim.tbl_extend("force", { line = 1, now = 1700000100 }, fields or {})
end

local function on_file(path)
  return ctx({ panel = { kind = "file", path = path } })
end

local function decide(r, doc, action, c)
  return core().decide(r, doc, action, c or ctx())
end

---`d`'s review once its view effect's `read` files arrived, as Review takes them; the review itself when no
---effect asks for a view.
local function entered(d, read)
  for _, e in ipairs(d.effects) do
    if e.view then
      return core().with_view(d.review, e.view, read or files())
    end
  end
  return d.review
end

local function kinds_of(effects)
  return vim.tbl_map(function(e)
    return e.kind
  end, effects)
end

-- The invariants every Review holds (AD-27) -------------------------------------------------------------

---Asserts `r` is well-formed: tracked iff open_pr; interdiff only while the ref is behind, carrying
---that ref's Baseline; files in path order.
local function assert_review(r)
  if r.target.kind == "open_pr" then
    eq("tracked", r.reviewed.kind, "an open PR tracks its reviewed head")
    truthy(type(r.reviewed.recorded) == "boolean", "recorded is a boolean")
  else
    eq({ kind = "untracked" }, r.reviewed, r.target.kind .. " tracks no reviewed head")
  end
  if r.view.kind == "interdiff" then
    eq("tracked", r.reviewed.kind, "interdiff only on a tracked review")
    eq("behind", r.reviewed.ref.kind, "interdiff only while the ref is behind")
    eq(r.reviewed.ref.baseline, r.view.baseline, "interdiff carries the ref's baseline")
  else
    truthy(r.view.kind == "full" or (r.view.kind == "narrowed" and type(r.view.sha) == "string"), vim.inspect(r.view))
  end
  truthy(r.layout == "inline" or r.layout == "split", "layout")
  for i = 2, #r.files do
    truthy(r.files[i - 1].path < r.files[i].path, "files in path order")
  end
end

local EFFECT_KINDS = {
  apply = true, record_reviewed = true, render = true, open_file = true, load_files = true, interdiff = true,
  follow_view = true, goto_worktree = true, open_url = true, panel_item = true, refresh = true, close = true,
}

-- new ----------------------------------------------------------------------------------------------------

describe("review_core.new", function()
  it("starts every target kind on the full view, inline, nothing folded or expanded", function()
    for _, kind in ipairs(KINDS) do
      local r = core().new(TARGETS[kind], files())
      eq(TARGETS[kind], r.target, kind)
      eq(files(), r.files, kind)
      eq({ kind = "full" }, r.view, kind)
      eq("inline", r.layout, kind)
      eq({}, r.folds, kind)
      eq({}, r.expanded, kind)
      eq(false, r.generated_expanded, kind)
    end
  end)

  it("tracks the reviewed head of an open PR only, with no ref read yet and nothing recorded", function()
    eq({ kind = "tracked", ref = { kind = "unread" }, recorded = false }, core().new(TARGETS.open_pr, files()).reviewed)
    for _, kind in ipairs({ "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }) do
      eq({ kind = "untracked" }, core().new(TARGETS[kind], files()).reviewed, kind)
    end
  end)

  it("property: the reviewed head is tracked iff the target is open_pr, for every target kind", function()
    property(function(rand)
      local fs = files()
      local picked = {}
      for _, f in ipairs(fs) do
        if rand(0, 1) == 1 then
          picked[#picked + 1] = f
        end
      end
      return { kind = KINDS[rand(1, #KINDS)], files = picked }
    end, function(c)
      local r = core().new(TARGETS[c.kind], c.files)
      eq(c.kind == "open_pr", r.reviewed.kind == "tracked", c.kind)
      assert_review(r)
    end)
  end)

  it("keeps files in path order whatever order they arrive in, leaving its input as it was", function()
    local given = { entry("src/b.lua", "M", BLOB.user), entry("a.lua", "A", BLOB.auth), entry("src/a.lua", "M", BLOB.util) }
    local before = vim.deepcopy(given)
    local r = core().new(TARGETS.commit, given)
    eq({ "a.lua", "src/a.lua", "src/b.lua" }, vim.tbl_map(function(f)
      return f.path
    end, r.files))
    eq(before, given, "the input list unchanged")
  end)

  it("refuses a target outside ReviewTarget", function()
    local ok, e = pcall(core().new, { kind = "gist" }, files())
    eq(false, ok)
    truthy(tostring(e):find("gist", 1, true), tostring(e))
  end)
end)

-- with_ref, recorded, should_record, cas_old ----------------------------------------------------------------

describe("review_core.with_ref", function()
  it("sets a newly loaded head's ref and resets recorded", function()
    local r = core().recorded(open_review(BEHIND))
    eq(true, r.reviewed.recorded)
    local again = core().with_ref(r, { kind = "at_head" })
    eq({ kind = "tracked", ref = { kind = "at_head" }, recorded = false }, again.reviewed)
    eq(true, r.reviewed.recorded, "the input review unchanged")
  end)

  it("refuses a review that tracks no reviewed head", function()
    for _, kind in ipairs({ "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }) do
      local ok, e = pcall(core().with_ref, core().new(TARGETS[kind], files()), BEHIND)
      eq(false, ok, kind)
      truthy(tostring(e):find("untracked", 1, true), tostring(e))
    end
  end)

  it("leaves the interdiff view when the ref is no longer behind", function()
    local r = entered(decide(open_review(BEHIND), EMPTY, "interdiff"))
    eq("interdiff", r.view.kind)
    eq({ kind = "full" }, core().with_ref(r, { kind = "at_head" }).view)
    eq({ kind = "full" }, core().with_ref(r, { kind = "none" }).view)
  end)

  it("keeps an interdiff view on the new ref's baseline while it is behind", function()
    local r = entered(decide(open_review(BEHIND), EMPTY, "interdiff"))
    local b2 = { reviewed = C1, commits = 1, rebased = true }
    eq({ kind = "interdiff", baseline = b2 }, core().with_ref(r, { kind = "behind", baseline = b2 }).view)
  end)

  it("keeps a narrowed or full view", function()
    local narrowed = entered(decide(open_review(), EMPTY, "open", ctx({ panel = { kind = "commit", sha = C1 } })))
    eq({ kind = "narrowed", sha = C1 }, core().with_ref(narrowed, BEHIND).view)
    eq({ kind = "full" }, core().with_ref(open_review(), BEHIND).view)
  end)
end)

describe("review_core.recorded", function()
  it("marks a tracked review recorded and refuses an untracked one", function()
    eq(true, core().recorded(open_review(BEHIND)).reviewed.recorded)
    local ok = pcall(core().recorded, core().new(TARGETS.commit, files()))
    eq(false, ok)
  end)
end)

describe("review_core.should_record and cas_old", function()
  it("records once per head: tracked, not yet recorded, the ref not at the head", function()
    eq(true, core().should_record(open_review({ kind = "none" })))
    eq(true, core().should_record(open_review(BEHIND)))
    eq(false, core().should_record(open_review({ kind = "at_head" })))
    eq(false, core().should_record(core().recorded(open_review(BEHIND))))
    for _, kind in ipairs({ "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }) do
      eq(false, core().should_record(core().new(TARGETS[kind], files())), kind)
    end
  end)

  it("the CAS's old value: none -> nil (the zero OID), behind -> the reviewed head, at_head -> the head", function()
    eq(nil, core().cas_old(open_review({ kind = "none" })))
    eq(false, (pcall(core().cas_old, core().new(TARGETS.open_pr, files()))), "a ref not read yet has no old value to name")
    eq(OLD, core().cas_old(open_review(BEHIND)))
    eq(HEAD, core().cas_old(open_review({ kind = "at_head" })))
  end)

  it("cas_old refuses an untracked review", function()
    eq(false, (pcall(core().cas_old, core().new(TARGETS.merged_pr, files()))))
  end)
end)

-- Viewed status and navigation ---------------------------------------------------------------------------------

describe("review_core.status_of", function()
  local r = open_review()
  local fs = files()

  it("viewed when the mark's blob is the entry's, changed for another blob, unviewed without a mark", function()
    local doc = doc_with({ ["src/auth.lua"] = BLOB.auth, ["src/user.lua"] = BLOB.util })
    eq("viewed", core().status_of(r, doc, fs[3]))
    eq("changed", core().status_of(r, doc, fs[6]))
    eq("unviewed", core().status_of(r, doc, fs[5]))
  end)

  it("a deleted file's mark is the zero object id of the head's length", function()
    eq("viewed", core().status_of(r, doc_with({ ["src/old.lua"] = ZERO }), fs[4]))
    eq("changed", core().status_of(r, doc_with({ ["src/old.lua"] = BLOB.auth }), fs[4]))
    local r256 = core().new(vim.tbl_extend("force", TARGETS.commit, { sha = ("f"):rep(64) }), fs)
    eq("viewed", core().status_of(r256, doc_with({ ["src/old.lua"] = ("0"):rep(64) }), fs[4]))
  end)

  it("a deleted mark (tombstone) is unviewed", function()
    local doc = doc_with({ ["src/auth.lua"] = BLOB.auth })
    doc = with_changes(doc, { { kind = "delete_viewed", path = "src/auth.lua" } })
    eq("unviewed", core().status_of(r, doc, fs[3]))
  end)
end)

describe("review_core.next_unviewed", function()
  local r = open_review()

  it("the first file after `from` in panel order that is not viewed, changed files included", function()
    local doc = doc_with({ ["src/old.lua"] = ZERO, ["src/token.lua"] = BLOB.auth })
    eq("src/token.lua", core().next_unviewed(r, doc, "src/auth.lua"), "a changed file is not viewed")
    doc = doc_with({ ["src/old.lua"] = ZERO })
    eq("src/token.lua", core().next_unviewed(r, doc, "src/auth.lua"), "past the viewed src/old.lua")
  end)

  it("wraps to the first unviewed file and never answers `from` itself", function()
    local doc = doc_with({ ["src/old.lua"] = ZERO, ["src/token.lua"] = BLOB.token, ["src/user.lua"] = BLOB.user, ["src/util.lua"] = BLOB.util })
    eq("src/auth.lua", core().next_unviewed(r, doc, "src/user.lua"))
    eq(nil, core().next_unviewed(r, doc, "src/auth.lua"), "the only unviewed file is from")
  end)

  it("starts at the first file without `from`, and answers nil when every file is viewed", function()
    eq("src/auth.lua", core().next_unviewed(r, EMPTY, nil))
    eq(nil, core().next_unviewed(r, all_viewed(), nil))
  end)

  it("skips collapsed generated files and reaches them, after the others, once expanded", function()
    local doc = doc_with({ ["src/token.lua"] = BLOB.token, ["src/user.lua"] = BLOB.user, ["src/util.lua"] = BLOB.util })
    eq("src/auth.lua", core().next_unviewed(r, doc, "src/old.lua"), "wraps past the collapsed generated files")
    local expanded = decide(r, EMPTY, "open", ctx({ panel = { kind = "generated" } })).review
    eq("gen/schema.lua", core().next_unviewed(expanded, doc, "src/old.lua"))
  end)
end)

describe("review_core.adjacent_file", function()
  local r = open_review()

  it("the next or previous file in panel order, nil past either end", function()
    eq("src/old.lua", core().adjacent_file(r, "src/auth.lua", 1))
    eq("src/auth.lua", core().adjacent_file(r, "src/old.lua", -1))
    eq(nil, core().adjacent_file(r, "src/util.lua", 1))
    eq(nil, core().adjacent_file(r, "src/auth.lua", -1))
  end)

  it("without `from` (or with a path outside the view), the first or last file", function()
    eq("src/auth.lua", core().adjacent_file(r, nil, 1))
    eq("src/util.lua", core().adjacent_file(r, nil, -1))
    eq("src/auth.lua", core().adjacent_file(r, "docs/none.md", 1))
  end)

  it("generated files come after the others once expanded", function()
    local expanded = decide(r, EMPTY, "open", ctx({ panel = { kind = "generated" } })).review
    eq("gen/schema.lua", core().adjacent_file(expanded, "src/util.lua", 1))
    eq("src/util.lua", core().adjacent_file(expanded, "gen/schema.lua", -1))
    eq("package-lock.json", core().adjacent_file(expanded, nil, -1))
  end)

  it("answers nil for a review without files", function()
    eq(nil, core().adjacent_file(core().new(TARGETS.open_pr, {}), nil, 1))
  end)
end)

describe("review_core.file_in_view", function()
  local r = open_review()

  it("the file asked for while the view lists it, a collapsed generated one too; else the first in panel order", function()
    eq("src/util.lua", core().file_in_view(r, "src/util.lua"))
    eq("package-lock.json", core().file_in_view(r, "package-lock.json"))
    eq("src/auth.lua", core().file_in_view(r, "docs/none.md"))
    eq("src/auth.lua", core().file_in_view(r, nil))
  end)

  it("nil when the view has no file to open: none at all, or only generated ones, collapsed", function()
    eq(nil, core().file_in_view(core().with_files(r, {}), "src/util.lua"))
    eq(nil, core().file_in_view(core().with_files(r, vim.list_slice(files(), 1, 2)), "src/util.lua"))
  end)
end)

-- summary ------------------------------------------------------------------------------------------------

describe("review_core.summary", function()
  it("AS-031: #142 · 3/7 · 1 draft", function()
    local doc = doc_with({ ["src/auth.lua"] = BLOB.auth, ["src/user.lua"] = BLOB.user, ["src/util.lua"] = BLOB.util }, { "d1" })
    eq("#142 · 3/7 · 1 draft", core().summary(open_review(), doc))
  end)

  it("FR-038: counts every file, generated ones included; changed marks are not viewed; drafts pluralize", function()
    eq("#142 · 0/7 · 0 drafts", core().summary(open_review(), EMPTY))
    local doc = doc_with({ ["gen/schema.lua"] = BLOB.gen, ["src/auth.lua"] = BLOB.util }, { "d1", "d2" })
    eq("#142 · 1/7 · 2 drafts", core().summary(open_review(), doc))
  end)

  it("a deleted draft is not counted", function()
    local doc = with_changes(doc_with({}, { "d1", "d2" }), { { kind = "delete_draft", id = "d1" } })
    eq("#142 · 0/7 · 1 draft", core().summary(open_review(), doc))
  end)

  it("names each target kind", function()
    eq("#120 · 0/7 · 0 drafts", core().summary(core().new(TARGETS.merged_pr, files()), EMPTY))
    eq("#130 · 0/7 · 0 drafts", core().summary(core().new(TARGETS.closed_pr, files()), EMPTY))
    eq("aaaaaaa · 0/7 · 0 drafts", core().summary(core().new(TARGETS.commit, files()), EMPTY))
    eq("feature/x · 0/7 · 0 drafts", core().summary(core().new(TARGETS.branch, files()), EMPTY))
    eq("main · 0/7 · 0 drafts", core().summary(core().new(TARGETS.since_last_look, files()), EMPTY))
  end)
end)

-- header -------------------------------------------------------------------------------------------------

describe("review_core.header", function()
  local now = { now = 1700000100 }

  it("an open PR: identity, author, base, checks, snapshot, no reviewed line before any review", function()
    eq({
      identity = "#142 Refactor auth",
      byline = { kind = "open_pr", author = ALICE, base = "main", checks = "passing", checkout = { kind = "snapshot" }, reviewed = { kind = "none" } },
    }, core().header(open_review({ kind = "none" }), now))
  end)

  it("an open PR's byline carries its reviewed ref as it was read", function()
    for _, ref in ipairs({ { kind = "none" }, { kind = "at_head" }, BEHIND }) do
      eq(ref, core().header(open_review(ref), now).byline.reviewed)
    end
  end)

  it("every ChecksState passes through", function()
    for _, checks in ipairs({ "passing", "failing", "pending", "none" }) do
      local t = vim.tbl_extend("force", TARGETS.open_pr, { pr = pr_core({ checks = checks }) })
      eq(checks, core().header(core().new(t, files()), now).byline.checks)
    end
  end)

  it("a checked-out open PR: private when lookout's worktree holds it, with the divergence counts", function()
    local function checkout(owner)
      local t = vim.tbl_extend("force", TARGETS.open_pr, {
        mode = { kind = "checked_out", owner = owner, root = "/repo", local_only = 2, pr_only = 1 },
      })
      return core().header(core().new(t, files()), now).byline.checkout
    end
    eq({ kind = "checked_out", private = false, local_only = 2, pr_only = 1 }, checkout("user"))
    eq({ kind = "checked_out", private = true, local_only = 2, pr_only = 1 }, checkout("private"))
  end)

  it("merged and closed PRs: their closer and time, no checkout and no reviewed line", function()
    eq({
      identity = "#120 Add login form",
      byline = { kind = "merged_pr", author = ALICE, base = "main", checks = "passing", merged_by = BOB, merged_at = 1699000000 },
    }, core().header(core().new(TARGETS.merged_pr, files()), now))
    eq({
      identity = "#130 Drop sessions",
      byline = { kind = "closed_pr", author = ALICE, base = "main", checks = "passing", closed_by = { kind = "unknown" }, closed_at = 1699500000 },
    }, core().header(core().new(TARGETS.closed_pr, files()), now))
  end)

  it("a commit: its 7-character SHA, subject and author", function()
    eq({
      identity = "aaaaaaa Trim the old module",
      byline = { kind = "commit", short_sha = "aaaaaaa", subject = "Trim the old module", author = "Carol" },
    }, core().header(core().new(TARGETS.commit, files()), now))
  end)

  it("a branch: its name and merge base; a detached HEAD names its commit", function()
    eq({
      identity = "feature/x",
      byline = { kind = "branch", branch = "feature/x", merge_base_short = "eeeeeee" },
    }, core().header(core().new(TARGETS.branch, files()), now))
    local detached = vim.tbl_extend("force", TARGETS.branch, { head = { kind = "detached", oid = C2 } })
    eq({
      identity = "detached at 2222222",
      byline = { kind = "branch", branch = "detached at 2222222", merge_base_short = "eeeeeee" },
    }, core().header(core().new(detached, files()), now))
  end)

  it("a catch-up: its branch and range", function()
    eq({
      identity = "main since your last look",
      byline = { kind = "since_last_look", branch = "main", from_short = "ccccccc", to_short = "aaaaaaa" },
    }, core().header(core().new(TARGETS.since_last_look, files()), now))
  end)

  it("is total over ReviewTarget: one Byline variant per target kind", function()
    for _, kind in ipairs(KINDS) do
      eq(kind, core().header(core().new(TARGETS[kind], files()), now).byline.kind, kind)
    end
  end)
end)

-- decide ------------------------------------------------------------------------------------------------

describe("review_core.decide: <Space> (toggle_viewed)", function()
  it("AS-027: marks an unviewed file viewed at its blob, asks to record, renders and opens the next unviewed file", function()
    local r = open_review({ kind = "none" })
    local d = decide(r, EMPTY, "toggle_viewed", on_file("src/auth.lua"))
    eq({
      { kind = "apply", changes = { { kind = "put_viewed", viewed = { path = "src/auth.lua", blob = BLOB.auth } } } },
      { kind = "record_reviewed" },
      { kind = "render", what = "panel" },
      { kind = "open_file", path = "src/old.lua" },
    }, d.effects)
    eq(r, d.review, "recorded only once its mark is saved, by the effect")
  end)

  it("records no second time at the same head", function()
    local r = core().recorded(open_review(BEHIND))
    local d = decide(r, EMPTY, "toggle_viewed", on_file("src/user.lua"))
    eq({ "apply", "render", "open_file" }, kinds_of(d.effects))
  end)

  it("records nothing at a head already reviewed, or for a review that tracks no head", function()
    eq({ "apply", "render", "open_file" }, kinds_of(decide(open_review({ kind = "at_head" }), EMPTY, "toggle_viewed", on_file("src/auth.lua")).effects))
    for _, kind in ipairs({ "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }) do
      local d = decide(core().new(TARGETS[kind], files()), EMPTY, "toggle_viewed", on_file("src/auth.lua"))
      eq({ "apply", "render", "open_file" }, kinds_of(d.effects), kind)
    end
  end)

  it("FR-035: a viewed file toggles back to unviewed, records nothing and stays", function()
    local doc = doc_with({ ["src/auth.lua"] = BLOB.auth })
    local d = decide(open_review(BEHIND), doc, "toggle_viewed", on_file("src/auth.lua"))
    eq({
      { kind = "apply", changes = { { kind = "delete_viewed", path = "src/auth.lua" } } },
      { kind = "render", what = "panel" },
    }, d.effects)
    eq(false, d.review.reviewed.recorded)
  end)

  it("AS-028: a file changed since viewed is marked viewed again at its new blob", function()
    local doc = doc_with({ ["src/auth.lua"] = BLOB.util })
    local d = decide(open_review({ kind = "at_head" }), doc, "toggle_viewed", on_file("src/auth.lua"))
    eq({ kind = "put_viewed", viewed = { path = "src/auth.lua", blob = BLOB.auth } }, d.effects[1].changes[1])
  end)

  it("a deleted file is marked at the zero object id", function()
    local d = decide(open_review({ kind = "at_head" }), EMPTY, "toggle_viewed", on_file("src/old.lua"))
    eq({ kind = "put_viewed", viewed = { path = "src/old.lua", blob = ZERO } }, d.effects[1].changes[1])
  end)

  it("works on a hunk line of an expanded diff, and skips viewed files when moving on", function()
    local doc = doc_with({ ["src/old.lua"] = ZERO })
    local d = decide(open_review({ kind = "at_head" }), doc, "toggle_viewed", ctx({ panel = { kind = "hunk", path = "src/auth.lua", line = 3 } }))
    eq("src/auth.lua", d.effects[1].changes[1].viewed.path)
    eq({ kind = "open_file", path = "src/token.lua" }, d.effects[#d.effects])
  end)

  it("opens nothing when no unviewed file is left", function()
    local all = every_viewed()
    all["src/util.lua"] = nil
    local d = decide(open_review({ kind = "at_head" }), doc_with(all), "toggle_viewed", on_file("src/util.lua"))
    eq({ "apply", "render" }, kinds_of(d.effects))
  end)

  it("does nothing off a file line, or on a path outside the view", function()
    local r = open_review()
    for _, c in ipairs({ ctx(), ctx({ panel = { kind = "generated" } }), ctx({ panel = { kind = "commit", sha = C1 } }), on_file("docs/none.md") }) do
      local d = decide(r, EMPTY, "toggle_viewed", c)
      eq({}, d.effects, vim.inspect(c.panel))
      eq(r, d.review)
    end
  end)
end)

describe("review_core.decide: <CR> (open) and <BS> (widen)", function()
  local r = open_review(BEHIND)

  it("opens a file, or a hunk line at its line", function()
    eq({ { kind = "open_file", path = "src/auth.lua" } }, decide(r, EMPTY, "open", on_file("src/auth.lua")).effects)
    eq({ { kind = "open_file", path = "src/auth.lua", line = 12 } }, decide(r, EMPTY, "open", ctx({ panel = { kind = "hunk", path = "src/auth.lua", line = 12 } })).effects)
  end)

  local NARROWED = { kind = "narrowed", sha = C1 }
  local THEN_DRAW = { { kind = "render", what = "panel" }, { kind = "follow_view" } } -- the pane last, on the view entered
  local on_commit = ctx({ panel = { kind = "commit", sha = C1 } })

  it("AS-029: asks to narrow to a commit, and <BS> to widen back to the whole review", function()
    local d = decide(r, EMPTY, "open", on_commit)
    eq({ { kind = "load_files", view = NARROWED }, unpack(THEN_DRAW) }, d.effects)
    local narrowed = entered(d, { entry("src/auth.lua", "M", BLOB.auth) })
    eq({ NARROWED, 1 }, { narrowed.view, #narrowed.files })
    local w = decide(narrowed, EMPTY, "widen")
    eq({ { kind = "load_files", view = { kind = "full" } }, unpack(THEN_DRAW) }, w.effects)
    eq({ kind = "full" }, entered(w).view)
  end)

  it("group.view-after-load: a view key leaves the review in the view whose files it has", function()
    eq(r, decide(r, EMPTY, "open", on_commit).review)
    eq(r, decide(r, EMPTY, "interdiff").review)
    local narrowed = core().with_view(r, NARROWED, {})
    eq(narrowed, decide(narrowed, EMPTY, "widen").review)
  end)

  it("group.view-after-load: while a commit's files are read, the same commit and i ask nothing more, <BS> takes it back, another commit replaces it", function()
    local function loading(fields)
      return ctx(vim.tbl_extend("force", { loading = NARROWED }, fields or {}))
    end
    eq({}, decide(r, EMPTY, "open", loading({ panel = { kind = "commit", sha = C1 } })).effects)
    eq({}, decide(r, EMPTY, "interdiff", loading()).effects)
    eq({ kind = "full" }, decide(r, EMPTY, "widen", loading()).effects[1].view)
    eq({ kind = "narrowed", sha = C2 }, decide(r, EMPTY, "open", loading({ panel = { kind = "commit", sha = C2 } })).effects[1].view)
    eq({}, decide(r, EMPTY, "interdiff", ctx({ loading = { kind = "interdiff", baseline = BASELINE } })).effects)
  end)

  it("<BS> on the whole review does nothing", function()
    eq({}, decide(r, EMPTY, "widen").effects)
  end)

  it("<BS> leaves the interdiff", function()
    local w = decide(entered(decide(r, EMPTY, "interdiff")), EMPTY, "widen")
    eq({ { kind = "load_files", view = { kind = "full" } }, unpack(THEN_DRAW) }, w.effects)
  end)

  it("hands thread and draft lines to the panel-item subscribers", function()
    for _, action in ipairs({ { kind = "thread", id = "T1" }, { kind = "draft", id = "D1" } }) do
      eq({ { kind = "panel_item", action = action } }, decide(r, EMPTY, "open", ctx({ panel = action })).effects)
    end
  end)

  it("toggles a section's fold from its default: description and commits start collapsed", function()
    local d = decide(r, EMPTY, "open", ctx({ panel = { kind = "toggle", section = "description" } }))
    eq(false, d.review.folds.description)
    eq({ { kind = "render", what = "panel" } }, d.effects)
    eq(true, decide(d.review, EMPTY, "open", ctx({ panel = { kind = "toggle", section = "description" } })).review.folds.description)
    eq(false, decide(r, EMPTY, "open", ctx({ panel = { kind = "toggle", section = "commits" } })).review.folds.commits)
    eq(true, decide(r, EMPTY, "open", ctx({ panel = { kind = "toggle", section = "files" } })).review.folds.files)
  end)

  it("a description body line collapses the description", function()
    local expanded = decide(r, EMPTY, "open", ctx({ panel = { kind = "toggle", section = "description" } })).review
    eq(true, decide(expanded, EMPTY, "open", ctx({ panel = { kind = "description" } })).review.folds.description)
  end)

  it("the generated-files line lists and hides them", function()
    local d = decide(r, EMPTY, "open", ctx({ panel = { kind = "generated" } }))
    eq(true, d.review.generated_expanded)
    eq({ { kind = "render", what = "panel" } }, d.effects)
    eq(false, decide(d.review, EMPTY, "open", ctx({ panel = { kind = "generated" } })).review.generated_expanded)
  end)

  it("the ↻ line enters the interdiff as `i` does", function()
    eq(decide(r, EMPTY, "interdiff"), decide(r, EMPTY, "open", ctx({ panel = { kind = "interdiff" } })))
  end)

  it("the identity lines and a line without an action do nothing", function()
    eq({}, decide(r, EMPTY, "open", ctx({ panel = { kind = "target" } })).effects)
    eq({}, decide(r, EMPTY, "open", ctx()).effects)
  end)

  it("leaves the review it was given as it was", function()
    local before = vim.deepcopy(r)
    decide(r, EMPTY, "open", ctx({ panel = { kind = "toggle", section = "files" } }))
    decide(r, EMPTY, "open", ctx({ panel = { kind = "commit", sha = C1 } }))
    decide(r, EMPTY, "expand_diff", on_file("src/auth.lua"))
    eq(before, r)
  end)
end)

describe("review_core.decide: i (interdiff)", function()
  it("FR-063: while behind, shows only what changed since the last review, over the PR's files", function()
    local r = open_review(BEHIND)
    local d = decide(r, EMPTY, "interdiff")
    eq({
      { kind = "interdiff", view = { kind = "interdiff", baseline = BASELINE }, paths = { "gen/schema.lua", "package-lock.json", "src/auth.lua", "src/old.lua", "src/token.lua", "src/user.lua", "src/util.lua" } },
      { kind = "render", what = "panel" },
      { kind = "follow_view" },
    }, d.effects)
  end)

  it("FR-063: a renamed file is asked for under both its paths, so a rename since the last review is read as one", function()
    local moved = vim.tbl_extend("force", entry("src/new.lua", "R", BLOB.auth), { old_path = "src/was.lua" })
    local r = core().with_ref(core().new(TARGETS.open_pr, { entry("src/auth.lua", "M", BLOB.auth), moved }), BEHIND)
    eq({ "src/auth.lua", "src/new.lua", "src/was.lua" }, decide(r, EMPTY, "interdiff").effects[1].paths)
  end)

  it("does nothing unless the ref is behind, or while narrowed or already in the interdiff", function()
    eq({}, decide(open_review({ kind = "none" }), EMPTY, "interdiff").effects)
    eq({}, decide(open_review({ kind = "at_head" }), EMPTY, "interdiff").effects)
    local narrowed = entered(decide(open_review(BEHIND), EMPTY, "open", ctx({ panel = { kind = "commit", sha = C1 } })))
    eq({}, decide(narrowed, EMPTY, "interdiff").effects)
    local inter = entered(decide(open_review(BEHIND), EMPTY, "interdiff"))
    eq({}, decide(inter, EMPTY, "interdiff").effects)
  end)

  it("does nothing on merged, closed, commit, branch or catch-up reviews", function()
    for _, kind in ipairs({ "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }) do
      local r = core().new(TARGETS[kind], files())
      local d = decide(r, EMPTY, "interdiff")
      eq({}, d.effects, kind)
      eq(r, d.review, kind)
    end
  end)
end)

describe("review_core.decide: navigation, layout, gF, R and q", function()
  local r = open_review({ kind = "at_head" })

  it("]f and [f open the adjacent file of the pane's file, or of the panel line's", function()
    eq({ { kind = "open_file", path = "src/old.lua" } }, decide(r, EMPTY, "next_file", ctx({ path = "src/auth.lua" })).effects)
    eq({ { kind = "open_file", path = "src/auth.lua" } }, decide(r, EMPTY, "prev_file", on_file("src/old.lua")).effects)
    eq({}, decide(r, EMPTY, "next_file", ctx({ path = "src/util.lua" })).effects, "past the last file")
    eq({ { kind = "open_file", path = "src/auth.lua" } }, decide(r, EMPTY, "next_file", ctx()).effects, "from nowhere: the first")
  end)

  it("FR-035: ]u opens the next unviewed file", function()
    local doc = doc_with({ ["src/old.lua"] = ZERO })
    eq({ { kind = "open_file", path = "src/token.lua" } }, decide(r, doc, "next_unviewed", ctx({ path = "src/auth.lua" })).effects)
    eq({}, decide(r, all_viewed(), "next_unviewed", ctx({ path = "src/auth.lua" })).effects)
  end)

  it("t toggles inline and side-by-side and re-renders the file", function()
    local d = decide(r, EMPTY, "toggle_layout", ctx({ path = "src/auth.lua", line = 47 }))
    eq("split", d.review.layout)
    eq({ { kind = "render", what = "file" } }, d.effects)
    eq("inline", decide(d.review, EMPTY, "toggle_layout", ctx()).review.layout)
  end)

  it("= expands and collapses a file's diff in the panel, from its file line or one of its hunk lines", function()
    local d = decide(r, EMPTY, "expand_diff", on_file("src/auth.lua"))
    eq({ ["src/auth.lua"] = true }, d.review.expanded)
    eq({ { kind = "render", what = "panel" } }, d.effects)
    local back = decide(d.review, EMPTY, "expand_diff", ctx({ panel = { kind = "hunk", path = "src/auth.lua", line = 4 } }))
    eq({}, back.review.expanded)
    eq({}, decide(r, EMPTY, "expand_diff", ctx({ panel = { kind = "commit", sha = C1 } })).effects)
  end)

  it("AS-030: gF opens the pane's line in the working tree; a hunk line at its line; a file line at its top", function()
    eq({ { kind = "goto_worktree", path = "src/auth.lua", line = 40 } }, decide(r, EMPTY, "goto_worktree", ctx({ path = "src/auth.lua", line = 40 })).effects)
    eq({ { kind = "goto_worktree", path = "src/auth.lua", line = 7 } }, decide(r, EMPTY, "goto_worktree", ctx({ panel = { kind = "hunk", path = "src/auth.lua", line = 7 } })).effects)
    eq({ { kind = "goto_worktree", path = "src/user.lua", line = 1 } }, decide(r, EMPTY, "goto_worktree", on_file("src/user.lua")).effects)
  end)

  it("gF does nothing on a deleted file, outside the view or off a file", function()
    eq({}, decide(r, EMPTY, "goto_worktree", ctx({ path = "src/old.lua", line = 2 })).effects)
    eq({}, decide(r, EMPTY, "goto_worktree", ctx({ path = "docs/none.md", line = 2 })).effects)
    eq({}, decide(r, EMPTY, "goto_worktree", ctx()).effects)
  end)

  it("R refreshes and q closes, on every target kind", function()
    for _, kind in ipairs(KINDS) do
      local k = core().new(TARGETS[kind], files())
      eq({ { kind = "refresh" } }, decide(k, EMPTY, "refresh").effects, kind)
      eq({ { kind = "close" } }, decide(k, EMPTY, "close").effects, kind)
    end
  end)

  it("actions other modules handle decide nothing here", function()
    for _, action in ipairs({ "next_hunk", "prev_hunk", "next_thread", "prev_thread", "thread_peek", "help", "submit", "caught_up", "comment", "suggest", "file_comment", "copy_notes", "browse" }) do
      local d = decide(r, EMPTY, action, on_file("src/auth.lua"))
      eq({}, d.effects, action)
      eq(r, d.review, action)
    end
  end)
end)

describe("review_core.with_files", function()
  it("replaces the view's files in path order, keeping the view", function()
    local inter = entered(decide(open_review(BEHIND), EMPTY, "interdiff"))
    local r = core().with_files(inter, { entry("src/util.lua", "M", BLOB.util), entry("src/token.lua", "A", BLOB.token) })
    eq({ "src/token.lua", "src/util.lua" }, vim.tbl_map(function(f)
      return f.path
    end, r.files))
    eq(inter.view, r.view)
    eq(7, #inter.files, "the input review unchanged")
  end)
end)

describe("review_core.with_view", function()
  it("takes the view and its files, in path order, and leaves the rest and the review it was given", function()
    local r = core().recorded(open_review(BEHIND))
    local before = vim.deepcopy(r)
    local view = { kind = "narrowed", sha = C1 }
    local got = core().with_view(r, view, { entry("src/util.lua", "M", BLOB.util), entry("src/auth.lua", "M", BLOB.auth) })
    eq(view, got.view)
    eq({ "src/auth.lua", "src/util.lua" }, vim.tbl_map(function(f)
      return f.path
    end, got.files))
    eq({ r.target, r.reviewed, r.folds }, { got.target, got.reviewed, got.folds })
    eq(before, r)
  end)
end)

describe("review_core.at_head: a narrowed view's files at the reviewed head's blobs", function()
  local AT_COMMIT = ("9"):rep(40)

  it("a file later commits changed, deleted or brought back has the head's blob, and its other fields stay the commit's", function()
    local whole = { entry("src/auth.lua", "M", BLOB.auth, { additions = 9 }), entry("src/gone.lua", "D", nil), entry("src/back.lua", "M", BLOB.user) }
    local commit = { entry("src/auth.lua", "M", AT_COMMIT), entry("src/gone.lua", "M", AT_COMMIT), entry("src/back.lua", "D", nil) }
    local before = vim.deepcopy({ commit, whole })
    eq(
      { entry("src/auth.lua", "M", BLOB.auth), entry("src/gone.lua", "M", nil), entry("src/back.lua", "D", BLOB.user) },
      core().at_head(commit, whole)
    )
    eq(before, { commit, whole }, "changes nothing it is given")
  end)

  it("a path the whole target does not list keeps the commit's blob", function()
    eq({ entry("src/reverted.lua", "M", AT_COMMIT) }, core().at_head({ entry("src/reverted.lua", "M", AT_COMMIT) }, {}))
  end)

  it("property: a mark made in a narrowed view reads the same in the whole target's view, for every file it lists", function()
    property(function(rand)
      local commit = vim.tbl_filter(function()
        return rand(1, 2) == 1
      end, files())
      return vim.tbl_map(function(f)
        f.blob = rand(1, 3) > 1 and AT_COMMIT or f.blob
        return f
      end, commit)
    end, function(commit)
      local r = open_review({ kind = "at_head" })
      local narrowed = core().with_view(r, { kind = "narrowed", sha = C1 }, core().at_head(commit, r.files))
      local doc = EMPTY
      for _, f in ipairs(narrowed.files) do
        eq("unviewed", core().status_of(narrowed, doc, f))
        doc = with_changes(doc, decide(narrowed, doc, "toggle_viewed", on_file(f.path)).effects[1].changes)
      end
      for _, f in ipairs(narrowed.files) do
        eq("viewed", core().status_of(narrowed, doc, f), f.path)
      end
      for _, f in ipairs(r.files) do
        local marked = doc.viewed[f.path] ~= nil
        eq(marked and "viewed" or "unviewed", core().status_of(r, doc, f), f.path)
      end
    end)
  end)
end)

-- Properties -------------------------------------------------------------------------------------------------

local ACTIONS = review_keys.ACTIONS
local REFS = { { kind = "none" }, { kind = "at_head" }, BEHIND, { kind = "behind", baseline = { reviewed = C2, commits = 1, rebased = true } } }

---A random panel action or nil.
local function gen_panel(rand)
  local paths = { "src/auth.lua", "src/old.lua", "gen/schema.lua", "docs/none.md" }
  local sections = { "description", "files", "threads", "pending", "outdated", "commits" }
  local pick = rand(1, 11)
  if pick == 1 then
    return { kind = "file", path = paths[rand(1, #paths)] }
  elseif pick == 2 then
    return { kind = "hunk", path = paths[rand(1, #paths)], line = rand(1, 60) }
  elseif pick == 3 then
    return { kind = "thread", id = "T" .. rand(1, 3) }
  elseif pick == 4 then
    return { kind = "draft", id = "D" .. rand(1, 3) }
  elseif pick == 5 then
    return { kind = "commit", sha = rand(0, 1) == 1 and C1 or C2 }
  elseif pick == 6 then
    return { kind = "toggle", section = sections[rand(1, #sections)] }
  elseif pick == 7 then
    return { kind = "interdiff" }
  elseif pick == 8 then
    return { kind = "description" }
  elseif pick == 9 then
    return { kind = "generated" }
  elseif pick == 10 then
    return { kind = "target" }
  end
  return nil
end

local function gen_ctx(rand)
  local paths = { "src/auth.lua", "src/util.lua", "src/old.lua", "package-lock.json" }
  return { line = rand(1, 80), now = 1700000000 + rand(0, 1000), panel = gen_panel(rand), path = rand(0, 2) > 0 and paths[rand(1, #paths)] or nil }
end

---A step: a key, or a newly loaded head (with_ref) on a tracked review.
local function gen_steps(rand, n)
  local steps = {}
  for i = 1, n do
    if rand(1, 8) == 1 then
      steps[i] = { ref = REFS[rand(1, #REFS)] }
    else
      steps[i] = { action = ACTIONS[rand(1, #ACTIONS)], ctx = gen_ctx(rand) }
    end
  end
  return steps
end

---A random review reached through the module's own functions, and a document of viewed marks.
local function gen_case(rand)
  local kind = KINDS[rand(1, #KINDS)]
  local viewed = {}
  for _, f in ipairs(files()) do
    local roll = rand(1, 3)
    if roll == 1 then
      viewed[f.path] = f.blob or ZERO
    elseif roll == 2 then
      viewed[f.path] = BLOB.gen
    end
  end
  return { kind = kind, ref = REFS[rand(1, #REFS)], steps = gen_steps(rand, rand(0, 25)), viewed = viewed }
end

local function start_case(c)
  local r = core().new(TARGETS[c.kind], files())
  if r.reviewed.kind == "tracked" then
    r = core().with_ref(r, c.ref)
  end
  return r
end

describe("review_core properties", function()
  it("decide is total: every action on every reachable review answers a well-formed review and closed effects", function()
    property(gen_case, function(c)
      local r, doc = start_case(c), doc_with(c.viewed)
      for _, step in ipairs(c.steps) do
        if step.ref then
          if r.reviewed.kind == "tracked" then
            r = core().with_ref(r, step.ref)
          end
        else
          local d = core().decide(r, doc, step.action, step.ctx)
          truthy(type(d) == "table" and type(d.effects) == "table", step.action)
          for _, e in ipairs(d.effects) do
            truthy(EFFECT_KINDS[e.kind], "an effect outside ReviewEffect: " .. vim.inspect(e))
          end
          eq(r.view, d.review.view, step.action .. " changed the view before its files were read")
          eq(r.files, d.review.files, step.action)
          r = entered(d)
        end
        assert_review(r)
      end
    end)
  end)

  it("decide never changes the review or the document it is given", function()
    property(gen_case, function(c)
      local r, doc = start_case(c), doc_with(c.viewed)
      for _, step in ipairs(c.steps) do
        if step.action then
          local given, r_before, doc_before = r, vim.deepcopy(r), vim.deepcopy(doc)
          r = entered(core().decide(r, doc, step.action, step.ctx))
          eq(r_before, given, step.action .. " changed the review it was given")
          eq(doc_before, doc, step.action .. " changed the document")
        end
      end
    end)
  end)

  it("with_target and rebuilt answer a well-formed review of the target given, from every reachable review", function()
    property(function(rand)
      local c = gen_case(rand)
      c.to = KINDS[rand(1, #KINDS)]
      return c
    end, function(c)
      local r, doc = start_case(c), doc_with(c.viewed)
      for _, step in ipairs(c.steps) do
        if step.action then
          r = entered(core().decide(r, doc, step.action, step.ctx))
        end
      end
      local again = core().with_target(r, vim.deepcopy(r.target))
      assert_review(again)
      eq(r, again, "the same target read again changes nothing")
      local rebuilt = core().rebuilt(r, TARGETS[c.to])
      assert_review(rebuilt)
      eq(vim.tbl_extend("force", core().new(TARGETS[c.to], {}), {
        layout = r.layout,
        folds = r.folds,
        expanded = r.expanded,
        generated_expanded = r.generated_expanded,
      }), rebuilt, "a new review, but for how the user has the panel")
    end)
  end)

  it("no function mutates its arguments; the transitions answer a new Review and decide a Decision", function()
    property(gen_case, function(c)
      local r, doc = start_case(c), doc_with(c.viewed)
      for _, step in ipairs(c.steps) do
        if step.action then
          r = entered(core().decide(r, doc, step.action, step.ctx))
        elseif r.reviewed.kind == "tracked" then
          r = core().with_ref(r, step.ref)
        end
      end
      local given = files()
      local args = { r = vim.deepcopy(r), doc = vim.deepcopy(doc), files = vim.deepcopy(given) }
      local tracked = r.reviewed.kind == "tracked"
      local transitions = {
        new = core().new(r.target, given),
        with_files = core().with_files(r, given),
        with_view = core().with_view(r, { kind = "full" }, given),
        with_target = core().with_target(r, r.target),
        rebuilt = core().rebuilt(r, r.target),
        with_ref = tracked and core().with_ref(r, BEHIND) or nil,
        recorded = tracked and core().recorded(r) or nil,
      }
      for name, out in pairs(transitions) do
        truthy(out ~= r, name .. " answered the review it was given")
        assert_review(out)
      end
      for _, f in ipairs(r.files) do
        core().status_of(r, doc, f)
      end
      for _, section in ipairs({ "description", "files", "threads", "pending", "outdated", "commits" }) do
        core().collapsed(r, section)
      end
      local from = r.files[1] and r.files[1].path
      core().next_unviewed(r, doc, from)
      core().adjacent_file(r, from, 1)
      core().adjacent_file(r, from, -1)
      core().file_in_view(r, from)
      core().should_record(r)
      if tracked then
        core().cas_old(r)
      end
      core().summary(r, doc)
      core().header(r, { now = 1700000100 })
      local d = core().decide(r, doc, ACTIONS[1], on_file("src/auth.lua"))
      truthy(type(d.review) == "table" and type(d.effects) == "table", "decide answers { review, effects }")
      eq(args.r, r, "a function changed the review it was given")
      eq(args.doc, doc, "a function changed the document it was given")
      eq(args.files, given, "a function changed the files it was given")
    end)
  end)

  it("with_target refuses a target of another kind, and with_view an interdiff of a review that tracks no head", function()
    for _, kind in ipairs(KINDS) do
      for _, other in ipairs(KINDS) do
        local taken = pcall(core().with_target, core().new(TARGETS[kind], files()), TARGETS[other])
        eq(kind == other, taken, kind .. " to " .. other)
      end
      local entered_it = pcall(core().with_view, core().new(TARGETS[kind], files()), { kind = "interdiff", baseline = BASELINE }, files())
      eq(kind == "open_pr", entered_it, "an interdiff of a " .. kind)
    end
  end)

  it("file_in_view answers a file of the view, keeps one it answered, and keeps any file the view lists", function()
    property(function(rand)
      local all, some = files(), {}
      for _, f in ipairs(all) do
        if rand(1, 2) == 1 then
          some[#some + 1] = f
        end
      end
      return { files = some, had = rand(1, 8) > 1 and all[rand(1, #all)].path or nil, expanded = rand(1, 2) == 1 }
    end, function(c)
      local r = core().with_view(open_review(), { kind = "narrowed", sha = C1 }, c.files)
      if c.expanded then
        r = decide(r, EMPTY, "open", ctx({ panel = { kind = "generated" } })).review
      end
      local listed = {}
      for _, f in ipairs(c.files) do
        listed[f.path] = true
        eq(f.path, core().file_in_view(r, f.path))
      end
      local path = core().file_in_view(r, c.had)
      eq(path, core().file_in_view(r, path))
      truthy(path == nil or listed[path], "a file the view does not list: " .. tostring(path))
      truthy(path or not (c.expanded and c.files[1]), "no file, though the view lists one")
    end)
  end)

  it("interdiff only while behind: decide enters it only from a behind ref, carrying its baseline", function()
    property(gen_case, function(c)
      local r, doc = start_case(c), doc_with(c.viewed)
      for _, step in ipairs(c.steps) do
        if step.action then
          local before = r
          r = entered(core().decide(r, doc, step.action, step.ctx))
          if r.view.kind == "interdiff" and before.view.kind ~= "interdiff" then
            eq("open_pr", r.target.kind)
            eq("behind", before.reviewed.ref.kind)
            eq(before.reviewed.ref.baseline, r.view.baseline)
          end
        elseif r.reviewed.kind == "tracked" then
          r = core().with_ref(r, step.ref)
        end
      end
    end)
  end)

  it("record_reviewed at most once per loaded head, only on an open PR whose ref was not at the head", function()
    property(gen_case, function(c)
      local r, doc = start_case(c), doc_with(c.viewed)
      local records = 0
      for _, step in ipairs(c.steps) do
        if step.ref then
          if r.reviewed.kind == "tracked" then
            r, records = core().with_ref(r, step.ref), 0
          end
        else
          local was = core().should_record(r)
          local d = core().decide(r, doc, step.action, step.ctx)
          local n = #vim.tbl_filter(function(e)
            return e.kind == "record_reviewed"
          end, d.effects)
          r = entered(d)
          if n > 0 then
            truthy(was, "recorded although should_record was false")
            eq("toggle_viewed", step.action)
            r = core().recorded(r) -- the effect ran
          end
          records = records + n
          truthy(records <= 1, "a second record_reviewed at one head")
        end
      end
    end)
  end)
end)

-- The working tree as I have it now (AS-069, FR-008) --------------------------------------------------------

local function hunk(old_start, old_lines, new_start, new_lines)
  return {
    old_start = old_start,
    old_count = #old_lines,
    new_start = new_start,
    new_count = #new_lines,
    old_lines = old_lines,
    new_lines = new_lines,
  }
end

local function file_diff(path, status, hunks)
  return { path = path, status = status, binary = false, hunks = hunks }
end

local function change(path, status, previous_path)
  return { path = path, status = status, previous_path = previous_path }
end

local SKIP = { kind = "skip" }
local THREE = { "one", "two", "three" }
local TWO_EDITED = file_diff("src/a.lua", "M", { hunk(2, { "two" }, 2, { "TWO" }) })

describe("review_core.apply_diff", function()
  it("lays a zero-context diff's new side over its old side: a change, an insertion after a line, a deletion", function()
    eq({ "one", "TWO", "three" }, core().apply_diff(THREE, TWO_EDITED))
    eq({ "one", "new", "two", "three" }, core().apply_diff(THREE, file_diff("p", "M", { hunk(1, {}, 2, { "new" }) })))
    eq({ "zero", "one", "two", "three" }, core().apply_diff(THREE, file_diff("p", "M", { hunk(0, {}, 1, { "zero" }) })))
    eq({ "one", "three" }, core().apply_diff(THREE, file_diff("p", "M", { hunk(2, { "two" }, 1, {}) })))
    eq({ "ONE", "two", "THREE", "four" }, core().apply_diff(THREE, file_diff("p", "M", { hunk(1, { "one" }, 1, { "ONE" }), hunk(3, { "three" }, 3, { "THREE", "four" }) })))
  end)

  it("no diff answers the base's lines, and a new file is its diff's new side", function()
    eq(THREE, core().apply_diff(THREE, nil))
    eq({ "a", "b" }, core().apply_diff({}, file_diff("p", "A", { hunk(0, {}, 1, { "a", "b" }) })))
  end)
end)

---A change git reports present, as a candidate.
local function reported(c)
  return { kind = "reported", change = c }
end

---A loaded buffer's file git does not report, as a candidate: "M".
local function unreported(path)
  return { kind = "unreported", change = change(path, "M") }
end

local A = reported(change("src/a.lua", "M"))

describe("review_core.worktree_candidates", function()
  it("every change but a deletion, reported, in git's order; then each loaded file git does not report, unreported, in path order", function()
    local changes = { change("src/b.lua", "M"), change("src/gone.lua", "D"), change("src/a.lua", "A") }
    local got = core().worktree_candidates(changes, { "src/z.lua", "src/b.lua", "src/c.lua", "src/z.lua" })
    eq({ reported(change("src/b.lua", "M")), reported(change("src/a.lua", "A")), unreported("src/c.lua"), unreported("src/z.lua") }, got)
  end)

  it("a loaded buffer of a deleted file or of a rename's old path is no candidate: git reported both paths", function()
    local changes = { change("src/gone.lua", "D"), change("src/new.lua", "R", "src/old.lua") }
    eq({ reported(change("src/new.lua", "R", "src/old.lua")) }, core().worktree_candidates(changes, { "src/gone.lua", "src/old.lua", "src/new.lua" }))
  end)

  it("changes nothing it is given", function()
    local changes, loaded = { change("src/b.lua", "M"), change("src/gone.lua", "D") }, { "src/z.lua", "src/c.lua" }
    local before = vim.deepcopy({ changes, loaded })
    core().worktree_candidates(changes, loaded)
    eq(before, { changes, loaded })
  end)
end)

---A loaded buffer whose diff from the merge base is `diff`, asked for at most once.
local function buffer(lines, diff)
  local asked = 0
  return {
    lines = lines,
    diff = function()
      asked = asked + 1
      assert(asked == 1, "a buffer's diff is asked for twice")
      return diff
    end,
  }
end

---A loaded buffer the rule must never diff, since the answer needs no diff of it: its lines are the file on
---disk (git's diff, or its reporting no change, already answers), or its path is no file git tracks.
local function never_diffed(lines)
  return {
    lines = lines,
    diff = function()
      error("a buffer was diffed again that needed no diff")
    end,
  }
end

describe("review_core.worktree_file", function()
  it("a reported file with no buffer loaded is the file on disk: the base with git's diff laid over it", function()
    eq({ kind = "file", candidate = A, content = { "one", "TWO", "three" }, diff = TWO_EDITED }, core().worktree_file({ candidate = A, base = THREE, disk_diff = TWO_EDITED }))
  end)

  it("a reported file whose buffer holds the file's own lines keeps git's diff, and the buffer is not diffed again", function()
    local got = core().worktree_file({ candidate = A, base = THREE, disk_diff = TWO_EDITED, buffer = never_diffed({ "one", "TWO", "three" }) })
    eq({ kind = "file", candidate = A, content = { "one", "TWO", "three" }, diff = TWO_EDITED }, got)
  end)

  it("AS-069: a reported file whose buffer holds unsaved edits is the buffer's lines and their diff from the merge base", function()
    local edited = { "one", "TWO", "three", "four" }
    local diff = file_diff("src/a.lua", "M", { hunk(2, { "two" }, 2, { "TWO" }), hunk(3, {}, 4, { "four" }) })
    eq({ kind = "file", candidate = A, content = edited, diff = diff }, core().worktree_file({ candidate = A, base = THREE, disk_diff = TWO_EDITED, buffer = buffer(edited, diff) }))
  end)

  it("AS-069: a reported file whose buffer's edits undo git's diff is kept, the buffer's lines with their empty diff: git listed it", function()
    local none = file_diff("src/a.lua", "M", {})
    eq({ kind = "file", candidate = A, content = THREE, diff = none }, core().worktree_file({ candidate = A, base = THREE, disk_diff = TWO_EDITED, buffer = buffer(vim.deepcopy(THREE), none) }))
  end)

  it("a new path (no base) is its diff's new side", function()
    local n = reported(change("src/n.lua", "A"))
    local added = file_diff("src/n.lua", "A", { hunk(0, {}, 1, { "n1", "n2" }) })
    eq({ kind = "file", candidate = n, content = { "n1", "n2" }, diff = added }, core().worktree_file({ candidate = n, base = nil, disk_diff = added }))
  end)

  it("a reported file with no change left is still a file: git listed it", function()
    eq({ kind = "file", candidate = A, content = THREE }, core().worktree_file({ candidate = A, base = THREE, buffer = never_diffed(THREE) }))
  end)

  it("a file emptied on disk is the empty file whether its buffer is loaded or not: a buffer always has a line", function()
    local gone = file_diff("src/a.lua", "M", { hunk(1, THREE, 0, {}) })
    local want = { kind = "file", candidate = A, content = {}, diff = gone }
    eq(want, core().worktree_file({ candidate = A, base = THREE, disk_diff = gone }))
    eq(want, core().worktree_file({ candidate = A, base = THREE, disk_diff = gone, buffer = never_diffed({ "" }) }))
  end)

  it("a binary file is the bytes on disk, which its lines are not: named so, its loaded buffer never diffed", function()
    local binary = vim.tbl_extend("force", file_diff("img/a.png", "M", {}), { binary = true })
    local c = reported(change("img/a.png", "M"))
    local want = { kind = "binary", candidate = c, content = { "\137PNG" }, diff = binary }
    eq(want, core().worktree_file({ candidate = c, base = { "\137PNG" }, disk_diff = binary }))
    eq(want, core().worktree_file({ candidate = c, base = { "\137PNG" }, disk_diff = binary, buffer = never_diffed({ "\137PNG", "more" }) }))
  end)

  it("AS-069: a file changed only in a loaded buffer's unsaved edits is the buffer's lines and their diff", function()
    local c = unreported("src/c.lua")
    local lines, diff = { "c1", "C2", "c3" }, file_diff("src/c.lua", "M", { hunk(2, { "c2" }, 2, { "C2", "c3" }) })
    eq({ kind = "file", candidate = c, content = lines, diff = diff }, core().worktree_file({ candidate = c, base = { "c1", "c2" }, buffer = buffer(lines, diff) }))
  end)

  it("AS-069: a loaded buffer git does not report whose lines are the merge base's is skipped, and not diffed again", function()
    eq(SKIP, core().worktree_file({ candidate = unreported("src/c.lua"), base = { "c1", "c2" }, buffer = never_diffed({ "c1", "c2" }) }))
  end)

  it("AS-069: a loaded buffer git does not report whose diff from the merge base is empty is skipped", function()
    eq(SKIP, core().worktree_file({ candidate = unreported("src/empty.lua"), base = {}, buffer = buffer({ "" }, file_diff("src/empty.lua", "M", {})) }))
  end)

  it("AS-069: a loaded buffer of a path the merge base lacks and git does not report is no file git tracks: skipped, and not diffed", function()
    eq(SKIP, core().worktree_file({ candidate = unreported("src/z.lua"), base = nil, buffer = never_diffed({ "zzz" }) }))
  end)
end)

describe("review_core.worktree_merge", function()
  it("each file's content, blob and diff by its candidate's path, in any order; an unreported file joins the changes in path order, a skipped one is left out", function()
    local changes = { change("src/a.lua", "M"), change("src/gone.lua", "D") }
    local gone = file_diff("src/gone.lua", "D", { hunk(1, { "x" }, 0, {}) })
    local diffs = { ["src/a.lua"] = TWO_EDITED, ["src/gone.lua"] = gone }
    local c_diff = file_diff("src/c.lua", "M", { hunk(2, { "c2" }, 2, { "C2" }) })
    local d_diff = file_diff("src/d.lua", "M", { hunk(1, { "d1" }, 1, { "D1" }) })
    local files = {
      { kind = "file", candidate = unreported("src/d.lua"), content = { "D1" }, diff = d_diff, blob = BLOB.user },
      SKIP,
      { kind = "file", candidate = unreported("src/c.lua"), content = { "c1", "C2" }, diff = c_diff, blob = BLOB.token },
      { kind = "binary", candidate = A, content = { "one", "TWO", "three" }, diff = TWO_EDITED, blob = BLOB.auth },
    }
    local before = vim.deepcopy({ changes, diffs, files })
    eq({
      changes = { change("src/a.lua", "M"), change("src/gone.lua", "D"), change("src/c.lua", "M"), change("src/d.lua", "M") },
      blobs = { ["src/a.lua"] = BLOB.auth, ["src/c.lua"] = BLOB.token, ["src/d.lua"] = BLOB.user },
      contents = { ["src/a.lua"] = { "one", "TWO", "three" }, ["src/c.lua"] = { "c1", "C2" }, ["src/d.lua"] = { "D1" } },
      diffs = { ["src/a.lua"] = TWO_EDITED, ["src/gone.lua"] = gone, ["src/c.lua"] = c_diff, ["src/d.lua"] = d_diff },
    }, core().worktree_merge(changes, diffs, files))
    eq(before, { changes, diffs, files }, "changes nothing it is given")
  end)

  it("with every answer skipped, the span's files are git's own, in new tables", function()
    local changes, diffs = { change("src/a.lua", "M") }, { ["src/a.lua"] = TWO_EDITED }
    local got = core().worktree_merge(changes, diffs, { SKIP, SKIP })
    eq({ changes = changes, blobs = {}, contents = {}, diffs = diffs }, got)
    truthy(got.changes ~= changes and got.diffs ~= diffs, "the given tables are not handed back")
  end)
end)

describe("review_core worktree properties", function()
  local PATHS = { "a", "b", "c", "d", "e", "f" }

  ---Distinct paths, each a change (a deletion, a rename from a path no other change names, a modification
  ---or an addition) or no change. Each path, and each rename's old path, is loaded or not, so a path that
  ---is no change is either only loaded or in neither list.
  local function gen_tree(rand)
    local changes, loaded = {}, {}
    for _, p in ipairs(PATHS) do
      local roll = rand(1, 5)
      if roll == 1 then
        changes[#changes + 1] = change(p, "D")
      elseif roll == 2 then
        changes[#changes + 1] = change(p, "R", "old/" .. p)
      elseif roll == 3 then
        changes[#changes + 1] = change(p, rand(1, 2) == 1 and "M" or "A")
      end
      if rand(1, 2) == 1 then
        loaded[#loaded + 1] = p
      end
      if roll == 2 and rand(1, 2) == 1 then
        loaded[#loaded + 1] = "old/" .. p
      end
    end
    return { changes = changes, loaded = loaded }
  end

  it("a deleted file is never a candidate; every other change is, reported; every loaded path git did not report is, once, unreported", function()
    property(gen_tree, function(t)
      local got = core().worktree_candidates(t.changes, t.loaded)
      local reported_paths, seen = {}, {}
      for _, c in ipairs(t.changes) do
        reported_paths[c.path], reported_paths[c.previous_path or c.path] = true, true
      end
      for _, c in ipairs(got) do
        local path = c.change.path
        truthy(c.change.status ~= "D", "a deletion is a candidate: " .. path)
        truthy(not seen[path], "a candidate twice: " .. path)
        seen[path] = true
        eq(reported_paths[path] and "reported" or "unreported", c.kind, path)
      end
      for _, p in ipairs(t.loaded) do
        truthy(reported_paths[p] or seen[p], "a loaded path git did not report is no candidate: " .. p)
      end
      for _, c in ipairs(t.changes) do
        eq(c.status ~= "D", seen[c.path] == true, c.path)
      end
    end)
  end)

  it("a reported file is always kept as the buffer's lines; an unreported one only when its buffer differs from the merge base; an unedited buffer is not diffed again", function()
    property(function(rand)
      return { base = gen.random_lines(rand, { max = 8 }), unreported = rand(1, 2) == 1, edit = rand(1, 3) }
    end, function(c)
      local candidate = c.unreported and unreported("p") or reported(change("p", "M"))
      local lines, diff, loaded = vim.deepcopy(c.base), nil, nil
      if c.edit == 1 then
        loaded = never_diffed(lines)
      else
        lines[#lines + 1] = "edited"
        diff = file_diff("p", "M", c.edit == 2 and { hunk(#c.base, {}, #lines, { "edited" }) } or {})
        loaded = buffer(lines, diff)
      end
      local got = core().worktree_file({ candidate = candidate, base = c.base, buffer = loaded })
      if c.unreported and c.edit ~= 2 then
        eq(SKIP, got)
      else
        eq({ kind = "file", candidate = candidate, content = lines, diff = diff }, got)
      end
    end)
  end)
end)

describe("review_core.opening and opening_at: the file a key's effects open", function()
  local OPEN, PANEL = { kind = "open_file", path = "a.lua" }, { kind = "render", what = "panel" }

  it("opening answers the file, and whether the panel is redrawn too", function()
    eq({ nil, false }, { core().opening({}) })
    eq({ "a.lua", false }, { core().opening({ OPEN }) })
    eq({ "a.lua", true }, { core().opening({ PANEL, OPEN }) })
    eq({ nil, false }, { core().opening({ { kind = "render", what = "file" } }) })
  end)

  it("opening_at puts the file at a line and leaves every other effect; without a line the file keeps its own", function()
    eq({ PANEL, { kind = "open_file", path = "a.lua", line = 7 } }, core().opening_at({ PANEL, OPEN }, 7))
    eq({ PANEL, OPEN }, core().opening_at({ PANEL, OPEN }, nil))
  end)
end)
