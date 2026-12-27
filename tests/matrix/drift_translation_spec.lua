-- Three owned rules:
--   1. (FR-053, SC-001, INV-2) Every line translation through local or head changes uses drift.
--      Owner: lua/lookout/core/drift.lua, the only caller of vim.text.diff / vim.diff.
--   2. (FR-011, INV-3) Every derivation of hunks from two versions of lines goes through drift.changes: as
--      hunks.from_lines, built on it, or read directly (core/inline.lua).
--      Owner: lua/lookout/core/drift.lua (changes), and lua/lookout/core/hunks.lua (from_lines).
--   3. (FR-010, INV-1) Every stored line draft and line note, working-tree notes included, is placed by one
--      rule, built on drift.translate_range. Owner: lua/lookout/core/placement.lua.
-- Siblings (one describe each when a row drives them): core/mapping.lua, core/placement.lua,
-- core/inline.lua (pairing, word spans, its changes), orchestrator/review.lua (gF, placing),
-- orchestrator/comments.lua (placing), orchestrator/branch_review.lua (diff, on_change's notes),
-- orchestrator/overlay.lua (marks, peek). Each sibling row drives the SCRIPTS below through its own entry
-- point and checks it agrees with drift.translate_range, or for a hunk derivation with hunks.from_lines.
-- Rows here: the owner (translate_range, changes, from_lines); core/mapping; core/placement (relocate; a
-- line, range and suggestion draft and a commit note through their item drift; place_drafts; a working-tree
-- note's worktree_relocations and place_worktree_note; and through setup: drafts written with the composer
-- on each script's head, a push of its new lines and R in the review panel, AS-045 / AS-046); core/inline
-- (added and deleted lines, the pairing of a change's lines and their word spans, against drift and
-- drift.word_spans; its deletions and additions are from_lines'); orchestrator/branch_review
-- (diff is from_lines', and on_change relocating a note through the drift from the lines it was placed on);
-- orchestrator/overlay (marks where drift puts a PR hunk's lines; the peek's diff is from_lines');
-- orchestrator/review (gF, through setup in the CT-5 review world).
-- Not covered: branch_review's viewed marks, which take no translation (a mark names a blob, and Review
-- compares blobs). The catch-all holds each sibling to drift: no file but core/drift.lua reaches
-- vim.text.diff or vim.diff; drift.translate_line is called only by core/inline.lua (what the
-- pane draws and where it and gF put the cursor);
-- relocate, relocation and place_* are defined only in core/placement.lua, and core/notes.lua requires no
-- core/drafts; and no hunk-rebuilding loop remains: no file but core/drift.lua builds a change record, and
-- no file but core/hunks.lua builds (or renumbers) a hunk record, except core/relay_item.lua, whose
-- all_added is a root commit's diff: one version of the file, so nothing is derived from two.

local driver = require("support.driver")
local scan = require("support.source_scan")

local function R(first, last)
  return { first = first, last = last }
end

---The shared edit scripts: an old and a new line list, and what drift answers for each range.
local SCRIPTS = {
  {
    name = "untouched",
    old = { "a", "b", "c", "d" },
    new = { "a", "b", "c", "d" },
    cases = {
      { range = R(1, 2), want = { kind = "same", range = R(1, 2) } },
      { range = R(1, 4), want = { kind = "same", range = R(1, 4) } },
    },
  },
  {
    name = "lines inserted above",
    old = { "a", "b", "c", "d" },
    new = { "x", "y", "a", "b", "c", "d" },
    cases = {
      { range = R(1, 1), want = { kind = "moved", range = R(3, 3) } },
      { range = R(2, 3), want = { kind = "moved", range = R(4, 5) } },
    },
  },
  {
    name = "line edited inside",
    old = { "a", "b", "c", "d" },
    new = { "a", "B", "c", "d" },
    cases = {
      { range = R(1, 3), want = { kind = "changed", range = R(1, 3) } },
      { range = R(2, 2), want = { kind = "changed", range = R(2, 2) } },
      { range = R(3, 4), want = { kind = "same", range = R(3, 4) } },
    },
  },
  {
    name = "line inserted inside",
    old = { "a", "b", "c" },
    new = { "a", "x", "b", "c" },
    cases = {
      { range = R(1, 2), want = { kind = "changed", range = R(1, 3) } },
      { range = R(1, 1), want = { kind = "same", range = R(1, 1) } },
      { range = R(2, 3), want = { kind = "moved", range = R(3, 4) } },
    },
  },
  {
    name = "lines deleted",
    old = { "a", "b", "c", "d", "e" },
    new = { "a", "d", "e" },
    cases = {
      { range = R(1, 2), want = { kind = "changed", range = R(1, 1) } },
      { range = R(2, 3), want = { kind = "gone", near = 1 } },
      { range = R(4, 5), want = { kind = "moved", range = R(2, 3) } },
    },
  },
  {
    name = "deleted at the top",
    old = { "a", "b", "c" },
    new = { "b", "c" },
    cases = {
      { range = R(1, 1), want = { kind = "gone", near = 0 } },
      { range = R(2, 3), want = { kind = "moved", range = R(1, 2) } },
    },
  },
  {
    name = "file emptied",
    old = { "a", "b" },
    new = {},
    cases = {
      { range = R(1, 2), want = { kind = "gone", near = 0 } },
    },
  },
}

---Ways to reach Neovim's diff function: vim.diff, or the vim.text module that holds vim.text.diff
---(any use of vim.text counts, so an alias such as `local t = vim.text` cannot hide `t.diff`).
local DIFF_ACCESS = {
  "vim%.text%f[^%w_]",
  "vim%.diff%f[^%w_]",
  "vim%s*%[%s*[\"']diff[\"']",
  "vim%s*%[%s*[\"']text[\"']",
  "[\"']vim%.text[\"']",
}

---Whether `source`'s code reaches the diff function. Comments are masked (support.source_scan, as every
---catch-all scans), strings kept: `require("vim.text")` counts, a comment naming vim.diff does not.
---@param source string
---@return boolean
local function reaches_diff(source)
  local code = scan.mask(source)
  for _, pattern in ipairs(DIFF_ACCESS) do
    if code:find(pattern) then
      return true
    end
  end
  return false
end

---What drift answers for base -> head: the numbers of the head lines no kept base line lands on (added),
---and the base lines drift does not keep (deleted), in order.
---@param old string[]
---@param new string[]
---@return integer[] added
---@return string[] deleted
local function from_drift(old, new)
  local drift = require("lookout.core.drift")
  local d = drift.compute(old, new)
  local kept, deleted = {}, {}
  for n = 1, #old do
    local t = drift.translate_line(d, n)
    if t.kind == "same" or t.kind == "moved" then
      kept[t.line] = true
    else
      deleted[#deleted + 1] = old[n]
    end
  end
  local added = {}
  for k = 1, #new do
    if not kept[k] then
      added[#added + 1] = k
    end
  end
  return added, deleted
end

---The lines before a -U0 hunk side: a side with no lines names the line it follows, else its first line.
---@param start integer
---@param count integer
---@return integer
local function lines_before(start, count)
  return count == 0 and start or start - 1
end

describe("owner: core/drift", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": drift.translate_range answers each range", function()
      local drift = require("lookout.core.drift")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        eq(case.want, drift.translate_range(d, case.range), vim.inspect(case.range))
      end
    end)

    it(script.name .. ": drift.changes holds exactly the old lines translate_range does not keep", function()
      local drift = require("lookout.core.drift")
      local d = drift.compute(script.old, script.new)
      local inside = {}
      for _, c in ipairs(drift.changes(d)) do
        for n = c.old_before + 1, c.old_before + c.old_count do
          inside[n] = true
        end
      end
      for n = 1, #script.old do
        local t = drift.translate_range(d, R(n, n))
        eq(t.kind ~= "same" and t.kind ~= "moved", inside[n] == true, "line " .. n)
      end
    end)

    it(script.name .. ": hunks.from_lines removes exactly the lines drift does not keep and adds the ones it brings in, each side numbered", function()
      local hunks = require("lookout.core.hunks")
      local added, removed = from_drift(script.old, script.new)
      local brought = vim.tbl_map(function(k)
        return script.new[k]
      end, added)
      local old_lines, new_lines = {}, {}
      for _, h in ipairs(hunks.from_lines(script.old, script.new)) do
        vim.list_extend(old_lines, h.old_lines)
        vim.list_extend(new_lines, h.new_lines)
        local old_before, new_before = lines_before(h.old_start, h.old_count), lines_before(h.new_start, h.new_count)
        eq(h.old_lines, vim.list_slice(script.old, old_before + 1, old_before + h.old_count), "old side numbered")
        eq(h.new_lines, vim.list_slice(script.new, new_before + 1, new_before + h.new_count), "new side numbered")
      end
      eq(removed, old_lines)
      eq(brought, new_lines)
    end)
  end
end)

---The PR hunk modifying old lines r of a script.
local function hunk_over(old, r)
  return {
    old_start = r.first,
    old_count = r.last - r.first + 1,
    new_start = r.first,
    new_count = 1,
    old_lines = vim.list_slice(old, r.first, r.last),
    new_lines = { "pr" },
  }
end

local MAPPED = { same = "exact", moved = "exact", changed = "nearby" }

---Where a PR hunk's old lines map, from drift's translation of them: same/moved → exact on the range;
---changed → nearby on it; gone → nearby on the line the deleted lines followed, clamped onto line 1.
---@param t lookout.Translation
---@return lookout.Mapping
local function mapped(t)
  return MAPPED[t.kind] and { kind = MAPPED[t.kind], range = t.range }
    or { kind = "nearby", range = R(math.max(t.near, 1), math.max(t.near, 1)) }
end

describe("sibling: core/mapping", function()
  -- A buffer always has a line, so an emptied file is no case.
  for _, script in ipairs(SCRIPTS) do
    if #script.new > 0 then
      it(script.name .. ": map_hunk agrees with drift.translate_range", function()
        local drift = require("lookout.core.drift")
        local mapping = require("lookout.core.mapping")
        local d = drift.compute(script.old, script.new)
        for _, case in ipairs(script.cases) do
          eq(mapped(case.want), mapping.map_hunk(hunk_over(script.old, case.range), d), vim.inspect(case.range))
        end
      end)

      it(script.name .. ": a pure addition marks the last line drift puts in place of the line it follows", function()
        local drift = require("lookout.core.drift")
        local mapping = require("lookout.core.mapping")
        local d = drift.compute(script.old, script.new)
        for k = 0, #script.old do
          local addition = { old_start = k, old_count = 0, new_start = k + 1, new_count = 1, old_lines = {}, new_lines = { "pr" } }
          local t = k > 0 and drift.translate_range(d, R(k, k))
          local after = not t and 0 or t.range and t.range.last or t.near
          eq({ kind = "insert", after = after }, mapping.map_hunk(addition, d), "after line " .. k)
        end
      end)
    end
  end
end)

---What anchor relocation makes of a translation (AD-6): same → anchored, moved → drifted, both on the
---range drift gives; any changed or gone line → outdated.
---@param t lookout.Translation
---@return lookout.Relocation
local function relocated(t)
  local kind = ({ same = "anchored", moved = "drifted" })[t.kind]
  return kind and { kind = kind, range = t.range } or { kind = "outdated", cause = "changed" }
end

describe("sibling: core/placement (anchors)", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": relocate agrees with drift.translate_range", function()
      local drift = require("lookout.core.drift")
      local placement = require("lookout.core.placement")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        eq(relocated(case.want), placement.relocate(placement.capture(script.old, case.range), d), vim.inspect(case.range))
      end
    end)
  end
end)

local SHA = ("c"):rep(40)

---A line draft of `kind` on `r` of `old`, written at SHA: `line` and `range` drafts take r as it is, a
---suggestion proposes its own lines back.
---@param kind "line"|"range"|"suggestion"
---@param old string[]
---@param r lookout.LineRange
---@return lookout.LineDraft
local function draft_on(kind, old, r)
  local d = { kind = kind, id = "d1", path = "drift/f.txt", side = "RIGHT", commit = SHA, snapshot = vim.list_slice(old, r.first, r.last), body = "b" }
  if kind == "line" then
    d.line = r.first
  else
    d.range = r
  end
  if kind == "suggestion" then
    d.replacement = vim.list_slice(d.snapshot)
  end
  return d
end

describe("sibling: core/placement (drafts)", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": place_line_draft agrees with drift.translate_range for a comment and a suggestion on each range", function()
      local drift = require("lookout.core.drift")
      local placement = require("lookout.core.placement")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        local r = case.range
        local want = relocated(drift.translate_range(d, r))
        eq(relocated(case.want), want, "the script's own answer, " .. vim.inspect(r))
        for _, kind in ipairs({ r.first == r.last and "line" or "range", "suggestion" }) do
          local draft = draft_on(kind, script.old, r)
          eq({ kind = "lines", draft = draft, relocation = want }, placement.place_line_draft(draft, { kind = "drift", drift = d }), kind .. " " .. vim.inspect(r))
        end
      end
    end)
  end

  it("a draft written at the loaded head stands on its own lines; one whose drift could not be read is outdated", function()
    local placement = require("lookout.core.placement")
    local old = SCRIPTS[1].old
    for _, r in ipairs({ R(1, 1), R(2, 4) }) do
      local draft = draft_on(r.first == r.last and "line" or "range", old, r)
      eq({ kind = "anchored", range = r }, placement.place_line_draft(draft, { kind = "head" }).relocation)
      eq({ kind = "outdated", cause = "unreadable" }, placement.place_line_draft(draft, { kind = "unreadable" }).relocation)
    end
  end)

  it("place_drafts hands each line draft the drift of its own side, commit and path", function()
    local drift = require("lookout.core.drift")
    local placement = require("lookout.core.placement")
    local script = SCRIPTS[2] -- lines inserted above
    local d = drift.compute(script.old, script.new)
    local line = draft_on("line", script.old, R(1, 1))
    local file = { kind = "file", id = "f1", path = "drift/f.txt", side = "RIGHT", commit = SHA, body = "whole file" }
    local asked = {}
    local placed = placement.place_drafts({ line, file }, function(side, commit, path)
      asked[#asked + 1] = { side, commit, path }
      return { kind = "drift", drift = d }
    end)
    eq({ { "RIGHT", SHA, "drift/f.txt" } }, asked, "one drift asked for, the line draft's")
    eq({ kind = "drifted", range = R(3, 3) }, placed[1].relocation)
    eq({ kind = "file", draft = file }, placed[2])
  end)
end)

describe("sibling: core/placement (notes)", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": place_line_note agrees with drift.translate_range", function()
      local drift = require("lookout.core.drift")
      local placement = require("lookout.core.placement")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        local r = case.range
        local note = { kind = "lines", id = "n1", path = "drift/f.txt", rev = { kind = "commit", sha = SHA }, range = r, snapshot = vim.list_slice(script.old, r.first, r.last), body = "b" }
        eq({ kind = "lines", note = note, relocation = relocated(case.want) }, placement.place_line_note(note, { kind = "drift", drift = d }), vim.inspect(r))
      end
    end)
  end
end)

---Scripts whose changes rewrite lines in place, so core/inline pairs base and head lines and marks the
---changed words.
local WORD_SCRIPTS = {
  {
    name = "words rewritten in two lines",
    old = { "local a = 1", "local b = 2", "return a + b" },
    new = { "local a = 10", "local bb = 2", "return a + b" },
  },
  {
    name = "more head lines than base lines in a change",
    old = { "x", "call(one)", "y" },
    new = { "x", "call(two)", "call(three)", "y" },
  },
}

describe("sibling: core/inline", function()
  local scripts = vim.list_extend(vim.list_slice(SCRIPTS), WORD_SCRIPTS)
  for _, script in ipairs(scripts) do
    it(script.name .. ": render's added lines, deleted lines and changed words agree with drift", function()
      local drift = require("lookout.core.drift")
      local inline = require("lookout.core.inline")
      local r = inline.render(script.old, script.new)
      local added, deleted = from_drift(script.old, script.new)
      eq(added, r.added, "the head lines a change brought in")
      local shown = {}
      for _, v in ipairs(r.virt_lines) do
        vim.list_extend(shown, v.lines)
      end
      eq(deleted, shown, "the base lines shown as deleted")
      -- A change's k-th base line pairs with its k-th head line: the deleted lines shown above head line
      -- `above` pair with the added lines from `above` on, and each pair's head words are drift's.
      local is_added = {}
      for _, n in ipairs(r.added) do
        is_added[n] = true
      end
      local words = {}
      for _, v in ipairs(r.virt_lines) do
        for k, base_line in ipairs(v.lines) do
          local line = v.above + k - 1
          if not is_added[line] then
            break
          end
          for _, s in ipairs(drift.word_spans(base_line, script.new[line]).new) do
            words[#words + 1] = { line = line, col = s.col, end_col = s.end_col }
          end
        end
      end
      eq(words, r.words, "each paired head line's changed words")
    end)

    it(script.name .. ": render draws hunks.from_lines' hunks: each one's base lines above the head line after it, its head lines added", function()
      local hunks = require("lookout.core.hunks")
      local inline = require("lookout.core.inline")
      local virt_lines, added = {}, {}
      for _, h in ipairs(hunks.from_lines(script.old, script.new)) do
        local new_before = lines_before(h.new_start, h.new_count)
        if h.old_count > 0 then
          virt_lines[#virt_lines + 1] = { above = new_before + 1, lines = h.old_lines }
        end
        for k = 1, h.new_count do
          added[#added + 1] = new_before + k
        end
      end
      local r = inline.render(script.old, script.new)
      eq(virt_lines, r.virt_lines)
      eq(added, r.added)
    end)
  end

  it("the word scripts pair lines and mark words, so the rows above test the pairing", function()
    local inline = require("lookout.core.inline")
    eq({ { line = 1, col = 10, end_col = 12 }, { line = 2, col = 6, end_col = 8 } }, inline.render(WORD_SCRIPTS[1].old, WORD_SCRIPTS[1].new).words)
    eq({ { line = 2, col = 5, end_col = 8 } }, inline.render(WORD_SCRIPTS[2].old, WORD_SCRIPTS[2].new).words)
  end)
end)

local NOTE_PATH = "drift/f.txt"

---A worktree lines note on `r` of `old`.
local function note_on(id, old, r)
  return { kind = "lines", id = id, path = NOTE_PATH, rev = { kind = "worktree" }, range = r, snapshot = vim.list_slice(old, r.first, r.last), body = id }
end

---A review document holding a note on each of the script's ranges, and the notes by id.
local function doc_of(script)
  local doc, by_id = { notes = {} }, {}
  for i, case in ipairs(script.cases) do
    local id = ("n%d"):format(i)
    by_id[id] = note_on(id, script.old, case.range)
    doc.notes[id] = { rev = "r1", at = 0, deleted = false, value = by_id[id] }
  end
  return doc, by_id
end

---The put_notes drift asks for: each note drift moves, at drift's range, in id order.
local function moves(script, by_id)
  local drift = require("lookout.core.drift")
  local d = drift.compute(script.old, script.new)
  local out = {}
  for i, case in ipairs(script.cases) do
    local t = drift.translate_range(d, case.range)
    if t.kind == "moved" then
      local id = ("n%d"):format(i)
      out[#out + 1] = { kind = "put_note", note = vim.tbl_extend("force", by_id[id], { range = t.range }) }
    end
  end
  return out
end

describe("sibling: core/placement (working-tree notes)", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": worktree_relocations moves each note drift moves, to drift's range, and no other, the old lines seen or not", function()
      local placement = require("lookout.core.placement")
      local doc, by_id = doc_of(script)
      eq(moves(script, by_id), placement.worktree_relocations(doc, NOTE_PATH, nil, script.new))
      eq(moves(script, by_id), placement.worktree_relocations(doc, NOTE_PATH, script.old, script.new))
    end)

    it(script.name .. ": place_worktree_note stands a relocated note on drift's range, and an unmoved one where it was; changed or gone, outdated", function()
      local drift = require("lookout.core.drift")
      local placement = require("lookout.core.placement")
      local d = drift.compute(script.old, script.new)
      for i, case in ipairs(script.cases) do
        local t = drift.translate_range(d, case.range)
        local n = note_on(("n%d"):format(i), script.old, case.range)
        if t.kind == "moved" then
          n.range = t.range -- where worktree_relocations puts it
        end
        eq(relocated(t), placement.place_worktree_note(n, script.new, case.range).relocation, vim.inspect(case.range))
      end
    end)
  end
end)

describe("sibling: orchestrator/branch_review", function()
  local PATH = NOTE_PATH
  local result = require("lookout.core.result")

  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": diff's hunks are hunks.from_lines' from the merge base to the buffer", function()
      local branch_review = require("lookout.orchestrator.branch_review")
      local hunks = require("lookout.core.hunks")
      eq(hunks.from_lines(script.old, script.new), branch_review.diff(PATH, script.old, script.new).hunks)
    end)

    it(script.name .. ": on_change relocates notes through the drift from the lines they were placed on to the new ones", function()
      local branch_review = require("lookout.orchestrator.branch_review")
      local objects = {}
      function objects:reads()
        return {
          show = function(_, _, cb)
            cb(result.ok(script.old))
          end,
        }
      end
      local review = branch_review.new(objects)
      local target = { kind = "branch", branch = "feat", base_branch = "main", merge_base = SHA, root = "/r" }
      local doc, by_id = doc_of(script)
      local answers = {}
      for _, lines in ipairs({ script.old, script.new }) do
        review:on_change(target, { path = PATH, base_path = PATH, was = script.old, now = lines }, doc, function(r)
          answers[#answers + 1] = r
        end)
      end
      eq(2, #answers, "both changes answered")
      eq({ ok = true, value = { diff = branch_review.diff(PATH, script.old, script.old), changes = {} } }, answers[1], "nothing moved yet")
      eq({ ok = true, value = { diff = branch_review.diff(PATH, script.old, script.new), changes = moves(script, by_id) } }, answers[2])
    end)
  end
end)

-- orchestrator/overlay through Overlay.new over plain fakes: one PR (#1) whose hunk in the file is the
-- given one over the given merge-base lines, and one buffer holding the given lines.
describe("sibling: orchestrator/overlay", function()
  local PATH = "drift/f.txt"
  local NOW = 1765411200
  local config = require("lookout.core.config")
  local results = require("support.results")

  ---The Overlay entered on a buffer of `lines`, and what it drew there.
  ---@param base string[]
  ---@param lines string[]
  ---@param h lookout.PrHunk
  ---@return lookout.OverlayOrchestrator, lookout.Overlay
  local function overlay_on(base, lines, h)
    local pr = {
      number = 1,
      title = "t",
      author = { kind = "user", login = "u" },
      is_draft = false,
      head_ref = "feature",
      head_oid = results.sha(1),
      base_ref = "main",
      updated_at = NOW,
      review_requested = false,
      viewer_is_author = false,
      files = { { path = PATH, additions = h.new_count, deletions = h.old_count } },
      files_truncated = false,
    }
    local session = {}
    function session:index_state()
      return { kind = "fresh", index = { prs = { pr }, total_open = 1, shown = 1 }, at = NOW, tried_at = NOW }
    end
    function session:facts()
      return {
        head = { kind = "branch", name = "main", oid = results.sha(50) },
        default_branch = "main",
        github = { reason = "origin", repo = { host = "github.com", owner = "o", name = "r" }, fetch = { kind = "remote", remote = "origin" } },
      }
    end
    function session:on_refreshed()
      return function() end
    end
    local cache = {}
    function cache:hunks(_, _, cb)
      cb(results.ok({ merge_base = results.sha(100), diff = { path = PATH, status = "M", binary = false, hunks = { h } }, base_lines = base }))
    end
    local drawn
    local overlay = require("lookout.orchestrator.overlay").new(session, cache, {
      view = {
        draw = function(_, ov)
          drawn = ov
        end,
        clear = function() end,
      },
      snapshot = function(bufnr)
        return { bufnr = bufnr, path = PATH, lines = vim.list_slice(lines), changedtick = 1 }
      end,
      config = assert(config.parse({}).value),
      now = function()
        return NOW
      end,
      labels = function()
        return true
      end,
      log = function() end,
    })
    overlay:buf_enter(1)
    return overlay, assert(drawn, "the overlay drew the buffer")
  end

  for _, script in ipairs(SCRIPTS) do
    if #script.new > 0 then
      it(script.name .. ": marks a PR hunk's lines where drift.translate_range puts them", function()
        for _, case in ipairs(script.cases) do
          local m = mapped(case.want)
          local want = {}
          for line = m.range.first, m.range.last do
            want[#want + 1] = { line = line, kind = m.kind, pr = 1, style = "open" }
          end
          local _, drawn = overlay_on(script.old, script.new, hunk_over(script.old, case.range))
          eq(want, drawn.marks, vim.inspect(case.range))
        end
      end)
    end

    it(script.name .. ": the peek diffs the PR's version against the buffer by hunks.from_lines, numbered past a line above", function()
      local hunks = require("lookout.core.hunks")
      -- the PR rewrites the whole file to the script's new lines; the buffer is its old lines under a new
      -- first line, so the old side is numbered one line down
      local rewrite = {
        old_start = 1,
        old_count = #script.old,
        new_start = #script.new == 0 and 0 or 1,
        new_count = #script.new,
        old_lines = script.old,
        new_lines = script.new,
      }
      local overlay = overlay_on(script.old, vim.list_extend({ "-- top" }, script.old), rewrite)
      local want = {}
      for _, h in ipairs(hunks.from_lines(script.old, script.new)) do
        want[#want + 1] = ("@@ -%d,%d +%d,%d @@"):format(h.old_start + 1, h.old_count, h.new_start, h.new_count)
        for _, l in ipairs(h.old_lines) do
          want[#want + 1] = "-" .. l
        end
        for _, l in ipairs(h.new_lines) do
          want[#want + 1] = "+" .. l
        end
      end
      eq(want, assert(overlay:peek(1, 2, 1)).diff)
    end)
  end
end)

-- core/placement through setup (AS-045, AS-046): each script's old lines are a file of PR #142's head; a
-- draft is written with the composer on each of its ranges; a push makes the file the script's new lines
-- and R in the panel reloads the review. Each draft whose lines drift keeps stays pending on drift's
-- range (↷ when moved); each whose lines changed or went is outdated, quoting the code it was written on.
describe("sibling: core/placement through setup (Review and Comments placing drafts at R)", function()
  local world = require("support.world")
  local rw = require("acceptance.support.review_world")
  local cw = require("acceptance.support.comments_world")

  local function span(r)
    return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
  end

  ---The lines from a panel section's header to the line before the next unindented line.
  local function section_block(name)
    local lines = rw.panel_lines()
    local first = rw.section(lines, name)
    if first == nil then
      return {}
    end
    local block = { lines[first] }
    for i = first + 1, #lines do
      if not vim.startswith(lines[i], "  ") then
        break
      end
      block[#block + 1] = lines[i]
    end
    return block
  end

  local function sorted(list)
    local out = vim.list_slice(list)
    table.sort(out)
    return out
  end

  ---The section's entries (quotes kept after their entry), each entry with its quotes as one string,
  ---sorted: the panel orders entries by its own rule, which this row does not decide.
  local function entries(block)
    local out = {}
    for i = 2, #block do
      if vim.startswith(block[i], "    > ") then
        out[#out] = out[#out] .. "\n" .. block[i]
      else
        out[#out + 1] = block[i]
      end
    end
    return sorted(out)
  end

  it("AS-045: every script: a draft whose lines drift keeps follows them (↷ when moved), and, AS-046, one whose lines changed or went is outdated quoting its code", function()
    local drift = require("lookout.core.drift")
    local w = rw.new()
    local heads, paths = {}, {}
    for i, script in ipairs(SCRIPTS) do
      paths[i] = ("drift/script%d.txt"):format(i)
      heads[paths[i]] = script.old
    end
    w:push(heads, "the drift scripts")
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(rw.PR) } }, {})
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), paths[#paths]) ~= nil
    end, 2 * world.WAIT_MS, "the review panel listing the drift scripts")

    local total = 0
    for i, script in ipairs(SCRIPTS) do
      rw.focus_file(paths[i])
      driver.press("<CR>")
      local win = await(function()
        local pane, buf = rw.pane()
        return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. paths[i]) and vim.deep_equal(script.old, rw.buf_lines(buf)) and pane
      end, nil, "the pane to show " .. paths[i])
      for j, case in ipairs(script.cases) do
        local r = case.range
        rw.focus(win, r.first)
        vim.api.nvim_win_call(win, function()
          vim.cmd("normal! zR")
        end)
        driver.press(r.first == r.last and "c" or ("V" .. ("j"):rep(r.last - r.first) .. "c"))
        await(function()
          return rw.in_float() and cw.editing() ~= nil
        end, nil, ("the composer on %s:%s"):format(paths[i], span(r)))
        driver.press(("<Esc>ggcGs%dc%d<Esc>"):format(i, j))
        vim.api.nvim_cmd({ cmd = "write" }, {})
        vim.api.nvim_cmd({ cmd = "close" }, {})
        total = total + 1
      end
    end
    await(function()
      return #cw.drafts(w) == total
    end, nil, total .. " drafts stored")

    local news = {}
    for i, script in ipairs(SCRIPTS) do
      news[paths[i]] = script.new
    end
    w:push(news, "the scripts' new lines")
    w:serve()

    local pending, outdated = {}, {}
    for i, script in ipairs(SCRIPTS) do
      local d = drift.compute(script.old, script.new)
      for j, case in ipairs(script.cases) do
        local t = drift.translate_range(d, case.range)
        local body = ("s%dc%d"):format(i, j)
        if t.kind == "same" or t.kind == "moved" then
          pending[#pending + 1] = ("  %s:%s%s  %s"):format(paths[i], span(t.range), t.kind == "moved" and " ↷" or "", body)
        else
          local quoted = vim.tbl_map(function(code)
            return "    > " .. code
          end, vim.list_slice(script.old, case.range.first, case.range.last))
          outdated[#outdated + 1] = table.concat(vim.list_extend({ ("  %s:%s  %s"):format(paths[i], span(case.range), body) }, quoted), "\n")
        end
      end
    end
    local want = {
      pending = { header = ("Pending  %d drafts"):format(#pending), entries = sorted(pending) },
      outdated = { header = ("Outdated  %d"):format(#outdated), entries = sorted(outdated) },
    }
    local function shown()
      local p, o = section_block("Pending"), section_block("Outdated")
      return { pending = { header = p[1], entries = entries(p) }, outdated = { header = o[1], entries = entries(o) } }
    end

    rw.focus_panel("^#142")
    driver.press("R")
    vim.wait(2 * world.WAIT_MS, function()
      return vim.deep_equal(want, shown())
    end, 10)
    eq(want, shown())
  end)
end)

-- gF through setup: each script's old lines are a file of PR #142's head (pushed to the CT-5 review
-- world's origin), its new lines that file in the user's working tree (staged, so `git diff <head>` sees
-- it). Review shows the file at the head; gF from each head line opens the working tree's file in a new
-- tab at the line Review translated, which must be the line drift.translate_range gives: the range's
-- first line, or for a gone line the line it followed, clamped onto line 1 (a buffer always has one).
describe("sibling: orchestrator/review (gF)", function()
  local world = require("support.world")
  local rw = require("acceptance.support.review_world")

  ---@param i integer
  ---@return string
  local function path_of(i)
    return ("drift/script%d.txt"):format(i)
  end

  ---The worktree line gF must land on from head line `n`, as drift answers it.
  local function landing(d, n)
    local drift = require("lookout.core.drift")
    local t = drift.translate_range(d, R(n, n))
    return math.max(1, t.near or t.range.first)
  end

  it("every script: gF from each head line lands on the working-tree line drift.translate_range gives", function()
    local drift = require("lookout.core.drift")
    local w = rw.new()
    local heads = {}
    for i, script in ipairs(SCRIPTS) do
      heads[path_of(i)] = script.old
    end
    w:push(heads, "the drift scripts")
    w:serve()
    vim.fn.mkdir(w:path("drift"), "p")
    local paths = {}
    for i, script in ipairs(SCRIPTS) do
      paths[i] = path_of(i)
      vim.fn.writefile(script.new, w:path(paths[i]))
    end
    w.repo:git(vim.list_extend({ "add", "--" }, paths))
    w:enter()
    require("lookout").setup(w:setup_opts())
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(rw.PR) } }, {})
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), paths[#paths]) ~= nil
    end, 2 * world.WAIT_MS, "the review panel listing the drift scripts")
    local review_tab = vim.api.nvim_get_current_tabpage()

    local got, want = {}, {}
    for i, script in ipairs(SCRIPTS) do
      rw.focus_file(paths[i])
      driver.press("<CR>")
      local win = await(function()
        local pane, buf = rw.pane()
        return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. paths[i])
          and vim.deep_equal(script.old, rw.buf_lines(buf)) and pane
      end, nil, "the pane to show " .. paths[i] .. " at the head")
      local d = drift.compute(script.old, script.new)
      for n = 1, #script.old do
        local case = ("%s, head line %d"):format(script.name, n)
        local tabs = #vim.api.nvim_list_tabpages()
        rw.focus(win, n)
        driver.press("gF")
        await(function()
          return #vim.api.nvim_list_tabpages() == tabs + 1 and rw.buf_path(vim.api.nvim_get_current_buf()) == w:path(paths[i])
        end, nil, "gF's tab for " .. case)
        got[case], want[case] = vim.api.nvim_win_get_cursor(0)[1], landing(d, n)
        vim.cmd("tabclose")
        vim.api.nvim_set_current_tabpage(review_tab)
      end
    end
    eq(want, got)
    -- the scripts' single-line cases, as written, hold too
    for i, script in ipairs(SCRIPTS) do
      for _, case in ipairs(script.cases) do
        local r, t = case.range, case.want
        if r.first == r.last then
          eq(math.max(1, t.near or t.range.first), got[("%s, head line %d"):format(script.name, r.first)], path_of(i))
        end
      end
    end
  end)
end)

describe("catch-all", function()
  it("recognises each way of reaching the diff function, and nothing else", function()
    for _, hit in ipairs({
      "local d = vim.diff(a, b)",
      "vim.text.diff(a, b, opts)",
      'local f = vim["diff"]',
      "local t = vim['text']",
      "local t = vim.text",
      'local t = require("vim.text")',
    }) do
      truthy(reaches_diff(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      "vim.o.diffopt",
      "vim.diffopt",
      "local diff = require('lookout.core.drift')",
      "vim.text_x",
      "-- only core/drift.lua calls vim.diff",
      "local d = drift.compute(a, b) -- not vim.text.diff",
      "--[[ vim.text.diff and\nvim['diff'] ]] local x = 1",
    }) do
      truthy(not reaches_diff(miss), "false alarm: " .. miss)
    end
  end)

  it("vim.text.diff and vim.diff appear only in core/drift.lua", function()
    local owner = "lua/lookout/core/drift.lua"
    local files = scan.shipped_lua()
    truthy(vim.tbl_contains(files, owner), "the scan did not find " .. owner)
    truthy(reaches_diff(scan.read(owner)), owner .. " no longer reaches the diff function")
    local offenders = vim.tbl_filter(function(rel)
      return rel ~= owner and reaches_diff(scan.read(rel))
    end, files)
    eq({}, offenders)
  end)

  it("drift.translate_line is called only by core/inline.lua (the pane's marks and line, and gF's)", function()
    local owner, pane = "lua/lookout/core/drift.lua", "lua/lookout/core/inline.lua"
    local function calls(src)
      return scan.code_hits(src, { "%f[%w_]translate_line%f[^%w_]" })
    end
    truthy(#calls(scan.read(pane)) > 0, pane .. " no longer translates lines through drift")
    eq({}, scan.offenders(scan.shipped_lua(), { [owner] = true, [pane] = true }, calls))
  end)

  ---Patterns for a definition of the function `name` (a Lua pattern): `function name(`,
  ---`function M.name(`, `name = function` and `["name"] = function`.
  ---@param name string
  ---@return string[]
  local function defined(name)
    return {
      "%f[%w_]function%s+[%w_.:]-%f[%w_]" .. name .. "%f[^%w_]%s*%(",
      "%f[%w_]" .. name .. "%s*=%s*function%f[^%w_]",
      "%[%s*[\"']" .. name .. "[\"']%s*%]%s*=%s*function%f[^%w_]",
    }
  end

  ---The placement rule's functions (INV-1).
  local PLACEMENT_DEFINITIONS = {}
  for _, name in ipairs({ "relocate", "relocation", "place_[%w_]+" }) do
    vim.list_extend(PLACEMENT_DEFINITIONS, defined(name))
  end

  it("recognises each way of defining a placement function, and not a call, a field or another name", function()
    for _, hit in ipairs({
      "function M.relocate(a, d)",
      "local function relocation(a, at)",
      "function placement:place_line_note(n)",
      "M.place_drafts = function(drafts)",
      "{ place_file_note = function(n) end }",
      "M['relocate'] = function() end",
    }) do
      truthy(#scan.code_hits(hit, PLACEMENT_DEFINITIONS) > 0, "missed: " .. hit)
    end
    for _, miss in ipairs({
      "placement.relocate(a, d)",
      "local r = placement.place_line_note(n, at)",
      "{ kind = 'lines', relocation = M.relocation(a, at) }",
      "local function apply_relocations(t)",
      "local function relocated(t)",
      "local function in_place_of(t)",
      "-- function M.relocate(a, d)",
    }) do
      eq({}, scan.code_hits(miss, PLACEMENT_DEFINITIONS), "false alarm: " .. miss)
    end
  end)

  it("INV-1: relocate, relocation and place_* are defined only in core/placement.lua", function()
    local owner = "lua/lookout/core/placement.lua"
    local function defines(src)
      return scan.code_hits(src, PLACEMENT_DEFINITIONS)
    end
    for _, name in ipairs({
      "relocate", "relocation", "place_file_draft", "place_line_draft", "place_drafts",
      "place_file_note", "place_line_note", "place_worktree_note",
    }) do
      eq(1, #scan.code_hits(scan.read(owner), defined(name)), owner .. " defines " .. name)
    end
    -- core/store_merge.lua's place_of names the path and line a lost item's message quotes: it places nothing.
    local offenders = vim.tbl_filter(function(hit)
      return not hit:find("^lua/lookout/core/store_merge%.lua line %d+: function place_of%($")
    end, scan.offenders(scan.shipped_lua(), { [owner] = true }, defines))
    eq({}, offenders)
  end)

  it("INV-1: core/notes.lua requires no core/drafts", function()
    local patterns = scan.require_patterns("lookout.core.drafts")
    truthy(#scan.code_hits(scan.read("lua/lookout/orchestrator/comments.lua"), patterns) > 0, "the scan finds a require of core/drafts")
    eq({}, scan.code_hits(scan.read("lua/lookout/core/notes.lua"), patterns))
  end)

  ---Patterns for any of `fields` written in a table constructor.
  ---@param fields string[]
  ---@return string[]
  local function built(fields)
    return vim.tbl_map(function(field)
      return "[{,;]%s*" .. field .. "%s*=%f[^=]"
    end, fields)
  end

  ---The fields of a change record: drift's old_before/new_before, the overlay's former old_first/new_first.
  local CHANGE_FIELDS = built({ "old_before", "new_before", "old_first", "new_first" })

  ---The fields that number a hunk record (lookout.PrHunk), as branch_review's former loop built them.
  local HUNK_FIELDS = built({ "old_start", "new_start" })

  it("recognises a change record being built, and not one being read", function()
    for _, hit in ipairs({ "x = { old_before = 1 }", "{ a = 1, new_before = j }", "{\n  old_first = i;" }) do
      truthy(#scan.code_hits(hit, CHANGE_FIELDS) > 0, "missed: " .. hit)
    end
    for _, miss in ipairs({ "c.old_before == 0", "{ c.old_before + 1 }", "local old_first = i", "-- { old_before = 1 }", "{ old_before == 1 }" }) do
      eq({}, scan.code_hits(miss, CHANGE_FIELDS), "false alarm: " .. miss)
    end
  end)

  it("no hunk-rebuilding loop remains: no file but core/drift.lua builds a change record", function()
    local owner = "lua/lookout/core/drift.lua"
    local function builds(src)
      return scan.code_hits(src, CHANGE_FIELDS)
    end
    truthy(#builds(scan.read(owner)) > 0, owner .. " no longer builds its changes")
    eq({}, scan.offenders(scan.shipped_lua(), { [owner] = true }, builds))
  end)

  it("recognises a hunk record being built or renumbered, and not one being read", function()
    for _, hit in ipairs({ "{ old_start = 1 }", "tbl_extend('force', c, { old_start = b + c.old_start })", "{\n  new_start = j," }) do
      truthy(#scan.code_hits(hit, HUNK_FIELDS) > 0, "missed: " .. hit)
    end
    for _, miss in ipairs({ "h.old_start == 0", "{ h.new_start - 1 }", "local old_start = 1", "-- { new_start = 1 }" }) do
      eq({}, scan.code_hits(miss, HUNK_FIELDS), "false alarm: " .. miss)
    end
  end)

  -- core/relay_item.lua is exempt: its all_added is a root commit's diff. A root commit has no earlier
  -- version of the file, so there are no two versions to derive hunks from.
  it("no hunk is derived or renumbered outside core/hunks.lua: no other file builds a hunk record", function()
    local owner = "lua/lookout/core/hunks.lua"
    local function builds(src)
      return scan.code_hits(src, HUNK_FIELDS)
    end
    truthy(#builds(scan.read(owner)) > 0, owner .. " no longer builds its hunks")
    eq({}, scan.offenders(scan.shipped_lua(), { [owner] = true, ["lua/lookout/core/relay_item.lua"] = true }, builds))
  end)
end)
