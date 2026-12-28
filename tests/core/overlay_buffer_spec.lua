-- core/overlay_buffer: one buffer's overlay of the open PRs changing its file (FR-001 to FR-011, AS-012 to
-- AS-014, SC-007). Pure: the index's PRs, what the HunkCache answered and the buffer's lines in; the PRs to ask
-- about, the marks, the peek, the picker's entries and what is known out. When it is asked and what is drawn is
-- orchestrator/overlay's.

local overlay_buffer = require("lookout.core.overlay_buffer")
local gen = require("support.gen")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local PATH = "src/a.lua"
local NOW = 1765411200
local REPO = { host = "github.com", owner = "acme", name = "widgets" }

---src/a.lua at the merge base: "line 1" .. "line 20".
local BASE = {}
for i = 1, 20 do
  BASE[i] = "line " .. i
end

---A PR hunk replacing the `old_count` base lines from `first` with `new_lines`.
local function change(first, old_count, new_lines)
  return {
    old_start = old_count == 0 and first - 1 or first,
    old_count = old_count,
    new_start = #new_lines == 0 and first - 1 or first,
    new_count = #new_lines,
    old_lines = vim.list_slice(BASE, first, first + old_count - 1),
    new_lines = new_lines,
  }
end

---The PrHunks of `hunks` over BASE.
local function answer(hunks)
  return ok({ merge_base = sha(100), diff = { path = PATH, status = "M", binary = false, hunks = hunks }, base_lines = BASE })
end

---PR n touching PATH; `over` replaces any field.
local function pr(n, over)
  return vim.tbl_extend("force", {
    number = n,
    title = "title " .. n,
    author = { kind = "user", login = "user" .. n },
    is_draft = false,
    head_ref = "feature/" .. n,
    head_oid = sha(n),
    base_ref = "main",
    updated_at = NOW - 2 * 86400,
    viewer_is_author = false,
    files = { { path = PATH, additions = 2, deletions = 1 } },
    files_truncated = false,
  }, over or {})
end

---@param head lookout.HeadState?
local function facts(head)
  return {
    head = head or { kind = "branch", name = "main", oid = sha(50) },
    default_branch = "main",
    github = { reason = "origin", repo = REPO, fetch = { kind = "remote", remote = "origin" } },
  }
end

local function candidates(prs, over)
  over = over or {}
  return overlay_buffer.candidates(facts(over.head), prs, PATH, over.include_drafts ~= false)
end

---Each candidate as "<pr>:<path asked about>".
local function asked(cands)
  return vim.tbl_map(function(c)
    return c.pr.number .. ":" .. overlay_buffer.asked_path(c)
  end, cands)
end

---`prs` loaded over `lines` (BASE by default) with one answer each.
---@return lookout.overlay_buffer.Loaded, lookout.overlay_buffer.Failure[]
local function load(prs, answers, last, lines)
  return overlay_buffer.load(PATH, candidates(prs), answers, last, lines or BASE)
end

---The PRs marking each marked line: { [line] = { pr, ... } }.
local function marks(l)
  local out = {}
  for _, m in ipairs(l.overlay.marks) do
    out[m.line] = out[m.line] or {}
    table.insert(out[m.line], m.pr)
  end
  return out
end

---The numbers of the PRs touching the file, in order.
local function touching(l)
  return vim.tbl_map(function(e)
    return e.pr.number
  end, overlay_buffer.touching(l, NOW))
end

local FAILED = { kind = "fetch_failed", from = "remote", op = "merge_base", detail = "timeout" }
local MISSING = { kind = "object_missing", sha = sha(2), pr = 2 }

describe("overlay_buffer.candidates", function()
  local OTHER = { path = "src/other.lua", additions = 1, deletions = 0 }

  it("asks about a PR listing the file under the file's path on the PR's head, in index order", function()
    local renamed = pr(8, { files = { OTHER, { path = "src/b.lua", previous_path = PATH, additions = 1, deletions = 1 } } })
    eq({ "8:src/b.lua", "1:" .. PATH }, asked(candidates({ renamed, pr(1) })))
  end)

  it("leaves out a PR whose list is whole and does not name the file", function()
    eq({}, candidates({ pr(9, { files = { OTHER } }) }))
  end)

  it("AS-008: asks about the buffer's own path when the list may hide the file: more files than it holds, or a rename", function()
    local truncated = pr(4, { files = { OTHER }, files_truncated = true })
    local renaming = pr(6, { files = { { path = "src/b.lua", renamed = true, additions = 1, deletions = 1 } } })
    eq({ "4:" .. PATH, "6:" .. PATH }, asked(candidates({ truncated, renaming })))
  end)

  it("FR-006, FR-007: leaves out the PR whose branch is checked out, and drafts unless they are asked for", function()
    local prs = { pr(1), pr(2, { is_draft = true }), pr(3) }
    local on_three = { kind = "branch", name = "feature/3", oid = sha(3) }
    eq({ "1:" .. PATH, "2:" .. PATH }, asked(candidates(prs, { head = on_three })))
    eq({ "1:" .. PATH }, asked(candidates(prs, { head = on_three, include_drafts = false })))
    eq(3, #candidates(prs, { head = { kind = "detached", oid = sha(3) } }), "no branch, so no PR is the checked-out one")
  end)
end)

describe("overlay_buffer.load", function()
  it("counts a PR that lists the file, hunks or none, and one that may hide it only when it has hunks there", function()
    local hiding = { files = {}, files_truncated = true }
    local prs = { pr(1), pr(4, hiding), pr(5, hiding) }
    local l = load(prs, { answer({}), answer({ change(2, 1, { "LINE 2" }) }), answer({}) })
    eq({ 1, 4 }, touching(l))
    eq({ [2] = { 4 } }, marks(l))
  end)

  it("SC-007: a PR whose hunks failed keeps those of the last load of the same file, else it is left out", function()
    local prs = { pr(1), pr(2) }
    local first = load(prs, { answer({ change(5, 1, { "LINE 5" }) }), answer({ change(9, 1, { "LINE 9" }) }) })
    local kept, failures = load(prs, { answer({ change(5, 1, { "LINE 5" }) }), err(FAILED) }, first)
    eq({ [5] = { 1 }, [9] = { 2 } }, marks(kept))
    eq({ { pr = 2, error = FAILED } }, kept.unread, "drawn, and still unread")
    eq(1, #failures)
    truthy(failures[1].line:find("the marks its last load drew stay", 1, true), failures[1].line)

    first.path = "src/other.lua"
    local without = load(prs, { answer({ change(5, 1, { "LINE 5" }) }), err(FAILED) }, first)
    eq({ [5] = { 1 } }, marks(without), "another file's hunks stand in for nothing")
  end)

  it("FR-074: tells in the background what leaves a PR out, and every missing object; marks that stay, in the log alone", function()
    local prs = { pr(2) }
    local drawn = load(prs, { answer({ change(9, 1, { "LINE 9" }) }) })
    local function notice(e, last)
      local _, failures = load(prs, { err(e) }, last)
      return failures[1].notice
    end
    eq(FAILED, notice(FAILED, nil))
    eq(nil, notice(FAILED, drawn))
    eq(MISSING, notice(MISSING, nil))
    eq(MISSING, notice(MISSING, drawn))
  end)

  it("property: on_lines is the load over those lines", function()
    local prs, answers = { pr(1), pr(2) }, { answer({ change(5, 2, { "LINE 5" }) }), answer({ change(11, 0, { "new" }) }) }
    property(function(rand)
      return gen.random_edit(rand, BASE, { non_empty = true })
    end, function(lines)
      eq(load(prs, answers, nil, lines), overlay_buffer.on_lines((load(prs, answers)), lines))
    end)
  end)
end)

describe("overlay_buffer.peek", function()
  local function peek(l, line, i)
    return overlay_buffer.peek(l, line, i or 1, REPO, NOW)
  end

  it("AS-012: titles the PR, diffs its version against the lines, and names the PR's line", function()
    local one = pr(1)
    local l = load({ one }, { answer({ change(5, 2, { "LINE 5", "LINE 6" }) }) })
    eq({
      pr = one,
      index = 1,
      count = 1,
      title = "#1 title 1 · user1 · 2d ago",
      diff = { "@@ -5,2 +5,2 @@", "-line 5", "-line 6", "+LINE 5", "+LINE 6" },
      url = "https://github.com/acme/widgets/pull/1",
      line = 6,
    }, peek(l, 6))
  end)

  it("AS-012: an insertion, a deletion and a trailing addition each get their own hunk, numbered past a local edit", function()
    local rewrite = change(5, 5, { "line 5", "NEW", "line 6", "line 8", "line 9", "TAIL" })
    local l = load({ pr(1) }, { answer({ rewrite }) }, nil, vim.list_extend({ "-- top" }, BASE))
    local p = assert(peek(l, 6))
    eq({ "@@ -6,0 +6,1 @@", "+NEW", "@@ -8,1 +7,0 @@", "-line 7", "@@ -10,0 +10,1 @@", "+TAIL" }, p.diff)
    eq(5, p.line)
  end)

  it("AS-012: an addition shows its lines after the line it follows; a deletion opens at the line before it", function()
    local l = load({ pr(1), pr(2) }, { answer({ change(11, 0, { "new a", "new b" }) }), answer({ change(15, 1, {}) }) })
    local added, removed = assert(peek(l, 10)), assert(peek(l, 15))
    eq({ "@@ -10,0 +11,2 @@", "+new a", "+new b" }, added.diff)
    eq({ "@@ -15,1 +14,0 @@", "-line 15" }, removed.diff)
    eq({ 11, 14 }, { added.line, removed.line })
  end)

  it("AS-013: two PRs on a line are 1 of 2 and 2 of 2; past the last, and on a line none marks, there is none", function()
    local gone = pr(4, { author = { kind = "unknown" } })
    local l = load({ pr(1), gone }, { answer({ change(5, 2, { "A", "B" }) }), answer({ change(5, 1, { "FIVE" }) }) })
    eq({ l.sources[1].candidate.pr, gone }, overlay_buffer.prs_at(l, 5))
    eq({ l.sources[1].candidate.pr }, overlay_buffer.prs_at(l, 6))
    eq({}, overlay_buffer.prs_at(l, 7))
    local first, second = assert(peek(l, 5, 1)), assert(peek(l, 5, 2))
    eq({ 1, 1, 2 }, { first.pr.number, first.index, first.count })
    eq({ 4, 2, 2 }, { second.pr.number, second.index, second.count })
    eq("#4 title 4 · unknown · 2d ago", second.title)
    eq(nil, peek(l, 5, 3))
    eq(nil, peek(l, 7))
  end)

  it("law: the peek's diff applied to the lines the PR marks gives the PR's version", function()
    local pool = { "line 4", "line 5", "line 6", "line 7", "LINE 5", "LINE 6", "x", "y" }
    local loaded = load({ pr(1) }, { answer({ change(5, 2, { "LINE 5", "LINE 6" }) }) })
    property(function(rand)
      return gen.random_lines(rand, { max = 4, alphabet = pool })
    end, function(replacement)
      local lines = vim.list_slice(BASE, 1, 4)
      vim.list_extend(vim.list_extend(lines, replacement), vim.list_slice(BASE, 7))
      local l = overlay_buffer.on_lines(loaded, lines)
      local first, last = l.overlay.marks[1].line, l.overlay.marks[#l.overlay.marks].line
      local p = assert(peek(l, first))
      local out, at, i = {}, first, 1
      while i <= #p.diff do
        local a, n = p.diff[i]:match("^@@ %-(%d+),(%d+) ")
        a, n = tonumber(a), tonumber(n)
        local from = n == 0 and a + 1 or a
        while at < from do
          out[#out + 1], at = lines[at], at + 1
        end
        at, i = at + n, i + 1
        while i <= #p.diff and not p.diff[i]:find("^@@") do
          if p.diff[i]:sub(1, 1) == "+" then
            out[#out + 1] = p.diff[i]:sub(2)
          end
          i = i + 1
        end
      end
      while at <= last do
        out[#out + 1], at = lines[at], at + 1
      end
      eq({ "LINE 5", "LINE 6" }, out)
    end)
  end)
end)

describe("overlay_buffer.touching", function()
  it("AS-014: an entry per touching PR: its list's counts for the file, else its hunks'; the hunks as the preview", function()
    local truncated = pr(4, { files = {}, files_truncated = true })
    local l = load({ pr(1), truncated }, {
      answer({ change(5, 1, { "LINE 5" }) }),
      answer({ change(2, 1, { "LINE 2" }), change(9, 0, { "x" }) }),
    })
    local entries = overlay_buffer.touching(l, NOW)
    eq({ "#1 title 1 · user1 · 2d ago · +2 −1", "#4 title 4 · user4 · 2d ago · +2 −1" }, vim.tbl_map(function(e)
      return e.text
    end, entries))
    eq({ "@@ -2,1 +2,1 @@", "-line 2", "+LINE 2", "@@ -8,0 +9,1 @@", "+x" }, entries[2].preview)
  end)
end)

describe("overlay_buffer.knowledge", function()
  local STATE = { kind = "stale", index = { prs = {}, total_open = 0, shown = 0 }, at = NOW, tried_at = NOW, error = FAILED }

  it("is what the index allows, then what the buffer is, then whether its hunks were read", function()
    local l = load({ pr(2) }, { err(FAILED) })
    local know = overlay_buffer.knowledge
    local reason = { kind = "no_github_remote" }
    eq({ kind = "off", reason = reason }, know({ kind = "off", reason = reason }, PATH, false, l))
    eq({ kind = "no_index", error = FAILED }, know({ kind = "failing", error = FAILED }, PATH, false, l))
    eq({ kind = "not_read" }, know({ kind = "empty" }, nil, false, nil))
    eq({ kind = "no_file" }, know(STATE, nil, false, l))
    eq({ kind = "not_read" }, know(STATE, PATH, true, l), "being read again")
    eq({ kind = "not_read" }, know(STATE, PATH, false, nil))
    eq({ kind = "not_read" }, know(STATE, "src/other.lua", false, l), "another file since its load")
    eq({ kind = "read", index = STATE, unread = { { pr = 2, error = FAILED } } }, know(STATE, PATH, false, l))
  end)
end)
